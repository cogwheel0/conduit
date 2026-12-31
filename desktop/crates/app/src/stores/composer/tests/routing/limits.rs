//! What one message to a Direct or Apple model may carry: the
//! files beside each other, counted in the order added, and judged
//! again when the files they were judged beside change.

use super::super::lasting::Disk;
use super::*;

mod picture_fit;

/// What a message's pictures may weigh together for the test's Direct
/// model, as the core's limits say.
const PICTURES_BUDGET: u64 = 20 * 1024 * 1024;

/// A picture file of `size` bytes in the test's own folder.
fn a_picture(name: &str, size: usize) -> PathBuf {
    let path = crate::temp_dir_kept_for_test().join(name);
    std::fs::write(&path, vec![0u8; size]).unwrap();
    path
}

type NamedGates = Arc<Mutex<Vec<(String, futures::channel::oneshot::Sender<()>)>>>;

/// Holds each file as the daemon does, judged when it is asked: a
/// `.zip` is not read; a picture is counted beside the tray's pictures
/// against [`PICTURES_BUDGET`], a document beside its documents against
/// four. Each answers once the test opens its gate.
fn budget_uploader(gates: NamedGates) -> Uploader {
    Arc::new(move |req: UploadRequest| {
        let tray = req
            .direct
            .as_ref()
            .map(|t| t.tray.clone())
            .unwrap_or_default();
        let image = req
            .content_type
            .as_deref()
            .is_some_and(|t| t.starts_with("image/"));
        let refusal = if req.name.ends_with(".zip") {
            Some(("unsupportedDocument", None))
        } else if image {
            let others: u64 = tray.iter().filter(|f| f.2).map(|f| f.1).sum();
            (others + req.bytes.len() as u64 > PICTURES_BUDGET)
                .then_some(("imagesTooLarge", Some(PICTURES_BUDGET)))
        } else {
            (tray.iter().filter(|f| !f.2).count() >= 4).then_some(("tooManyDocuments", Some(4)))
        };
        let id = format!("direct-local:held-{}", req.name);
        let (tx, rx) = futures::channel::oneshot::channel();
        gates.lock().unwrap().push((req.name.clone(), tx));
        Box::pin(async move {
            let _ = rx.await;
            match refusal {
                Some((reason, limit)) => Err(UploadError {
                    message: reason.into(),
                    retry: Retry::Manual,
                    wait: Duration::ZERO,
                    reason: Some(reason.into()),
                    limit,
                    refusal: None,
                    said: None,
                }),
                None => uploaded(&id),
            }
        })
    })
}

/// Lets `name`'s upload answer, the oldest one waiting.
fn open_gate(gates: &NamedGates, name: &str, cx: &mut TestAppContext) {
    let gate = {
        let mut gates = gates.lock().unwrap();
        let at = gates.iter().position(|(n, _)| n == name).expect(name);
        gates.remove(at).1
    };
    let _ = gate.send(());
    cx.run_until_parked();
}

/// Lets every upload answer, those it starts too.
fn open_all_gates(gates: &NamedGates, cx: &mut TestAppContext) {
    loop {
        let waiting: Vec<_> = std::mem::take(&mut *gates.lock().unwrap());
        if waiting.is_empty() {
            return;
        }
        for (_, gate) in waiting {
            let _ = gate.send(());
        }
        cx.run_until_parked();
    }
}

/// A store whose uploads go through [`budget_uploader`], on a Direct
/// chat.
fn budget_store(cx: &mut TestAppContext) -> (FakeDaemon, Entity<ComposerStore>, NamedGates) {
    budget_store_with(None, cx)
}

/// [`budget_store`], its pictures turned into JPEGs by `converter`.
fn budget_store_with(
    converter: Option<Converter>,
    cx: &mut TestAppContext,
) -> (FakeDaemon, Entity<ComposerStore>, NamedGates) {
    budget_store_over(None, converter, cx)
}

/// [`budget_store_with`], over the drafts of `disk`, which copies files so.
fn budget_store_over(
    disk: Option<(&Disk, Copies)>,
    converter: Option<Converter>,
    cx: &mut TestAppContext,
) -> (FakeDaemon, Entity<ComposerStore>, NamedGates) {
    const LISTS: &[(&str, &[&str])] = &[("c-direct", &[DIRECT])];
    let daemon = FakeDaemon::new();
    core_verdicts(&daemon, true);
    match &disk {
        Some((disk, _)) => disk.answer_drafts(&daemon),
        None => {
            daemon.returns::<methods::DraftsGet>(Draft::default());
        }
    }
    models_by_chat(&daemon, LISTS);
    let gates: NamedGates = Arc::default();
    let rpc = daemon.rpc();
    let uploader = budget_uploader(gates.clone());
    let store = cx.new(|cx| {
        let mut s = ComposerStore::new(rpc, Some(uploader)).with_converter(converter);
        if let Some((_, copies)) = disk {
            s.keep_items(copies, cx);
        }
        s
    });
    open_chat(&store, "c-direct", cx);
    (daemon, store, gates)
}

/// A picture still being converted, first seen at `size`.
fn converting(store: &Entity<ComposerStore>, size: u64, cx: &mut TestAppContext) -> u64 {
    store.update(cx, |s, _| {
        s.next_id += 1;
        let mut heron = Attachment::held_for_test(s.next_id, "Heron.heic", "");
        heron.to = None;
        heron.state = UploadState::Converting;
        heron.size = size;
        heron.content_type = Some("image/jpeg".into());
        s.attachments.push(heron);
        s.next_id
    })
}

fn done(store: &Entity<ComposerStore>, name: &str, cx: &mut TestAppContext) -> bool {
    store.read_with(cx, |s, _| {
        s.attachments
            .iter()
            .any(|a| a.name == name && matches!(a.state, UploadState::Done { .. }))
    })
}

/// Review (4877301619, 4877531582): a picture refused beside one still
/// converting, counted at its first size, is judged again once the
/// converted picture's own size is known, whichever lands first: the
/// refusal or the converted picture.
#[gpui_kit::test]
fn a_picture_refused_beside_one_converting_is_judged_again_at_its_converted_size(
    cx: &mut TestAppContext,
) {
    const MIB: u64 = 1024 * 1024;
    for refusal_first in [true, false] {
        let (_daemon, store, gates) = budget_store(cx);
        let seen = events(&store, cx);
        let heic = converting(&store, 19 * MIB, cx);
        let egret = a_picture("Egret.png", 2 * 1024 * 1024);
        store.update(cx, |s, cx| s.add_paths(std::slice::from_ref(&egret), cx));
        cx.run_until_parked();
        let egret_id = store.read_with(cx, |s, _| s.attachments[1].local_id);
        if refusal_first {
            open_gate(&gates, "Egret.png", cx);
            store.read_with(cx, |s, _| assert!(s.attachments[1].failed()));
        }
        // The conversion lands: a 1 MB JPEG.
        store.update(cx, |s, cx| {
            s.upload(heic, Arc::new(vec![0; MIB as usize]), cx)
        });
        cx.run_until_parked();
        open_all_gates(&gates, cx);
        assert!(
            done(&store, "Heron.heic", cx),
            "refusal first: {refusal_first}"
        );
        assert!(
            done(&store, "Egret.png", cx),
            "still refused (refusal first: {refusal_first})"
        );
        // Review (4880887160): tried again on its own, its refusal's notice
        // goes with the refusal.
        if refusal_first {
            assert!(
                seen.lock()
                    .unwrap()
                    .contains(&ComposerEvent::FileGone { id: egret_id }),
                "its refusal still said"
            );
        }
    }
}

/// Review (4877531565): a document refused for the message's count
/// beside a file refused since (a `.zip` counted while still on its
/// way) is judged again without it, whichever refusal lands first.
#[gpui_kit::test]
fn a_file_refused_beside_one_refused_since_is_judged_again(cx: &mut TestAppContext) {
    for zip_first in [true, false] {
        let (_daemon, store, gates) = budget_store(cx);
        let notes: Vec<PathBuf> = ["a.txt", "b.txt", "c.txt"]
            .iter()
            .map(|n| a_file(n))
            .collect();
        store.update(cx, |s, cx| s.add_paths(&notes, cx));
        cx.run_until_parked();
        open_all_gates(&gates, cx);
        let seeds = a_file("seeds.zip");
        let fourth = a_file("d.txt");
        store.update(cx, |s, cx| s.add_paths(&[seeds, fourth], cx));
        cx.run_until_parked();
        let order = if zip_first {
            ["seeds.zip", "d.txt"]
        } else {
            ["d.txt", "seeds.zip"]
        };
        for name in order {
            open_gate(&gates, name, cx);
        }
        open_all_gates(&gates, cx);
        assert!(
            done(&store, "d.txt", cx),
            "still refused (zip first: {zip_first})"
        );
        store.read_with(cx, |s, _| {
            let zip = s
                .attachments
                .iter()
                .find(|a| a.name == "seeds.zip")
                .unwrap();
            assert!(zip.failed());
        });
    }
}

/// Review (4875467567), Greptile's case: two pictures for a Direct
/// model, each under the 20 MB a message's pictures may weigh, over it
/// together, added together. Whichever upload answers first, the second
/// is refused with its sentence and never shown ready; with its chip
/// removed, Send carries the first.
#[gpui_kit::test]
fn two_pictures_over_the_budget_together_refuse_the_second_whichever_answers_first(
    cx: &mut TestAppContext,
) {
    const LISTS: &[(&str, &[&str])] = &[("c-direct", &[DIRECT])];
    for answers_first in ["Heron.png", "Egret.png"] {
        let daemon = FakeDaemon::new();
        core_verdicts(&daemon, true);
        daemon.returns::<methods::DraftsGet>(Draft::default());
        models_by_chat(&daemon, LISTS);
        let gates: NamedGates = Arc::default();
        let rpc = daemon.rpc();
        let uploader = budget_uploader(gates.clone());
        let store = cx.new(|_| ComposerStore::new(rpc, Some(uploader)).with_converter(None));
        let seen = events(&store, cx);
        open_chat(&store, "c-direct", cx);
        let heron = a_picture("Heron.png", 12 * 1024 * 1024);
        let egret = a_picture("Egret.png", 12 * 1024 * 1024);
        store.update(cx, |s, cx| s.add_paths(&[heron, egret], cx));
        cx.run_until_parked();
        let order = match answers_first {
            "Heron.png" => ["Heron.png", "Egret.png"],
            _ => ["Egret.png", "Heron.png"],
        };
        for name in order {
            let gate = {
                let mut gates = gates.lock().unwrap();
                let at = gates.iter().position(|(n, _)| n == name).expect(name);
                gates.remove(at).1
            };
            let _ = gate.send(());
            cx.run_until_parked();
            store.read_with(cx, |s, _| {
                assert!(
                    !matches!(s.attachments[1].state, UploadState::Done { .. }),
                    "the second shown ready ({answers_first} answered first)"
                );
            });
        }
        store.read_with(cx, |s, _| {
            assert!(matches!(s.attachments[0].state, UploadState::Done { .. }));
            assert_eq!(s.attachments[1].refusal(), Some(Refusal::NotYetForModel));
        });
        assert!(
            seen.lock()
                .unwrap()
                .contains(&ComposerEvent::DirectFileRefused {
                    id: 2,
                    name: "Egret.png".into(),
                    reason: "imagesTooLarge".into(),
                    limit: Some(PICTURES_BUDGET),
                }),
            "no sentence ({answers_first} answered first)"
        );
        let second = store.read_with(cx, |s, _| s.attachments[1].local_id);
        store.update(cx, |s, cx| {
            s.remove_attachment(second, cx);
            let turn = s.take_turn(vec![], cx).expect("Send waits");
            assert_eq!(turn.file_ids, ["direct-local:held-Heron.png".to_string()]);
        });
    }
}

/// Review (4875467567): a picture still being read or converted when
/// one added after it is held counts beside it, so the later one is the
/// one refused, whichever read ends first.
#[gpui_kit::test]
fn a_picture_still_converting_counts_beside_one_added_after_it(cx: &mut TestAppContext) {
    const LISTS: &[(&str, &[&str])] = &[("c-direct", &[DIRECT])];
    let (_daemon, store, _, _gates) = gated_routed_store(LISTS, cx);
    let targets = direct_targets(&store);
    open_chat(&store, "c-direct", cx);
    store.update(cx, |s, _| {
        s.next_id += 1;
        let mut heron = Attachment::held_for_test(s.next_id, "Heron.heic", "");
        heron.to = None;
        heron.state = UploadState::Converting;
        heron.size = 12 * 1024 * 1024;
        heron.content_type = Some("image/heic".into());
        s.attachments.push(heron);
    });
    let egret = a_picture("Egret.png", 12 * 1024 * 1024);
    store.update(cx, |s, cx| s.add_paths(std::slice::from_ref(&egret), cx));
    cx.run_until_parked();
    let trays: Vec<_> = targets
        .lock()
        .unwrap()
        .iter()
        .map(|t| t.tray.clone())
        .collect();
    assert_eq!(
        trays,
        [vec![("Heron.heic".to_string(), 12 * 1024 * 1024, true)]]
    );
}

/// Review (4875467567): the daemon's own count at send refusing a file
/// the composer let through (sizes counted another way, a picture sent
/// inline): the message comes back with that file marked, with the
/// daemon's reason and its sentence, and let go; the other stays ready.
/// Never the same ready chips again.
#[gpui_kit::test]
fn a_file_the_daemon_refuses_at_send_comes_back_marked_with_its_reason(cx: &mut TestAppContext) {
    const LISTS: &[(&str, &[&str])] = &[("c-direct", &[DIRECT])];
    for (reason, limit) in [("imagesTooLarge", PICTURES_BUDGET), ("tooManyDocuments", 4)] {
        let (daemon, store, _asked) = routed_store(LISTS, true, cx);
        let seen = events(&store, cx);
        open_chat(&store, "c-direct", cx);
        let one = a_file("Tide table.txt");
        let two = a_file("Moon phases.txt");
        store.update(cx, |s, cx| s.add_paths(&[one, two], cx));
        cx.run_until_parked();
        let mut used = store.update(cx, |s, cx| {
            let used = s.one_shot();
            assert!(s.take_turn(vec![], cx).is_some(), "not sent");
            used
        });
        // `turns.send`'s answer, as the daemon gives it.
        let mut refusal = conduit_daemon::RpcError::new(conduit_protocol::ErrorCode::InvalidParams);
        refusal.args.insert("reason".into(), reason.into());
        refusal.args.insert("limit".into(), limit.to_string());
        refusal
            .args
            .insert("fileId".into(), "direct-local:held-Moon phases.txt".into());
        store.update(cx, |s, cx| {
            let refused = used.refused_with(&refusal);
            assert!(s.give_back(used, cx));
            s.file_refused(refused.expect("not marked"), cx);
        });
        cx.run_until_parked();
        store.read_with(cx, |s, _| {
            assert!(matches!(s.attachments[0].state, UploadState::Done { .. }));
            let moon = &s.attachments[1];
            assert_eq!(moon.refusal(), Some(Refusal::NotYetForModel), "{reason}");
            assert!(moon.can_retry());
            assert!(s.send_blocked());
        });
        assert!(released(&daemon).contains(&"direct-local:held-Moon phases.txt".to_string()));
        assert!(
            seen.lock()
                .unwrap()
                .contains(&ComposerEvent::DirectFileRefused {
                    id: 2,
                    name: "Moon phases.txt".into(),
                    reason: reason.into(),
                    limit: Some(limit),
                }),
            "{reason}: no sentence"
        );
    }
}

/// Review (4873525472): a file refused for the message's limits is tried
/// again on its own once another is removed, as its notice says.
#[gpui_kit::test]
fn a_file_over_the_limits_goes_once_another_is_removed(cx: &mut TestAppContext) {
    const LISTS: &[(&str, &[&str])] = &[("c-direct", &[DIRECT])];
    let daemon = FakeDaemon::new();
    core_verdicts(&daemon, true);
    daemon.returns::<methods::DraftsGet>(Draft::default());
    models_by_chat(&daemon, LISTS);
    let tries: Arc<Mutex<u32>> = Arc::default();
    let counted = tries.clone();
    let uploader: Uploader = Arc::new(move |req: UploadRequest| {
        let refuse = req.name == "Moon phases.txt" && {
            let mut n = counted.lock().unwrap();
            *n += 1;
            *n == 1
        };
        let id = format!("direct-local:held-{}", req.name);
        Box::pin(async move {
            if refuse {
                Err(UploadError {
                    message: "too many documents".into(),
                    retry: Retry::Manual,
                    wait: Duration::ZERO,
                    reason: Some("tooManyDocuments".into()),
                    limit: Some(1),
                    refusal: None,
                    said: None,
                })
            } else {
                uploaded(&id)
            }
        })
    });
    let rpc = daemon.rpc();
    let store = cx.new(|_| ComposerStore::new(rpc, Some(uploader)).with_converter(None));
    open_chat(&store, "c-direct", cx);
    for name in ["Tide table.txt", "Moon phases.txt"] {
        let file = a_file(name);
        store.update(cx, |s, cx| s.add_paths(std::slice::from_ref(&file), cx));
        cx.run_until_parked();
    }
    let first = store.read_with(cx, |s, _| {
        assert!(s.attachments[1].failed());
        s.attachments[0].local_id
    });
    store.update(cx, |s, cx| s.remove_attachment(first, cx));
    cx.run_until_parked();
    store.read_with(cx, |s, _| assert!(s.attachments[0].on_device()));
    assert_eq!(*tries.lock().unwrap(), 2);
}

/// Review (4877531633): a file held on this computer that is gone when
/// the message is sent (a cleaner, a sweep) comes back failed with Try
/// Again, which holds it anew from the composer's own copy.
#[gpui_kit::test]
fn a_held_file_gone_at_send_comes_back_for_try_again(cx: &mut TestAppContext) {
    const LISTS: &[(&str, &[&str])] = &[("c-direct", &[DIRECT])];
    let (_daemon, store, asked) = routed_store(LISTS, true, cx);
    let seen = events(&store, cx);
    open_chat(&store, "c-direct", cx);
    let notes = a_file("Tide table.txt");
    store.update(cx, |s, cx| s.add_paths(std::slice::from_ref(&notes), cx));
    cx.run_until_parked();
    let mut used = store.update(cx, |s, cx| {
        let used = s.one_shot();
        assert!(s.take_turn(vec![], cx).is_some(), "not sent");
        used
    });
    let mut gone = conduit_daemon::RpcError::new(conduit_protocol::ErrorCode::NotFound);
    gone.args.insert("reason".into(), "heldFileGone".into());
    gone.args
        .insert("fileId".into(), "direct-local:held-Tide table.txt".into());
    store.update(cx, |s, cx| {
        let refused = used.refused_with(&gone);
        assert!(s.give_back(used, cx));
        s.file_refused(refused.expect("not marked"), cx);
    });
    let id = store.read_with(cx, |s, _| {
        let a = &s.attachments[0];
        assert!(a.failed() && a.can_retry());
        assert_eq!(a.refusal(), None, "said to be for another model");
        a.local_id
    });
    assert!(
        seen.lock()
            .unwrap()
            .contains(&ComposerEvent::AttachmentFailed {
                id: Some(id),
                name: "Tide table.txt".into(),
                https_only: None,
                said: None,
            })
    );
    store.update(cx, |s, cx| s.retry_attachment(id, cx));
    cx.run_until_parked();
    assert_eq!(sent_to(&asked, UploadTo::Device).len(), 2);
    store.read_with(cx, |s, _| assert!(s.attachments[0].on_device()));
}

/// Review (4875467540 / 4875466506): a file refused for a Direct
/// model's limits, with an Open WebUI model picked since, is not sent
/// there when another file is removed: only Try Again sends it.
#[gpui_kit::test]
fn a_file_over_a_direct_models_limits_never_goes_up_on_its_own(cx: &mut TestAppContext) {
    const LISTS: &[(&str, &[&str])] = &[("c-direct", &[DIRECT, "kestrel"])];
    let daemon = FakeDaemon::new();
    core_verdicts(&daemon, true);
    daemon.returns::<methods::DraftsGet>(Draft::default());
    models_by_chat(&daemon, LISTS);
    selects_from(&daemon, LISTS[0].1);
    let asked: UploadLog = Arc::default();
    let log = asked.clone();
    let uploader: Uploader = Arc::new(move |req: UploadRequest| {
        log.lock().unwrap().push((req.name.clone(), req.to));
        let refuse = req.name == "Y.txt" && req.to == UploadTo::Device;
        let id = format!("held-{}", req.name);
        Box::pin(async move {
            if refuse {
                Err(UploadError {
                    message: "too many documents".into(),
                    retry: Retry::Manual,
                    wait: Duration::ZERO,
                    reason: Some("tooManyDocuments".into()),
                    limit: Some(1),
                    refusal: None,
                    said: None,
                })
            } else {
                uploaded(&id)
            }
        })
    });
    let rpc = daemon.rpc();
    let store = cx.new(|_| ComposerStore::new(rpc, Some(uploader)).with_converter(None));
    open_chat(&store, "c-direct", cx);
    for name in ["X.txt", "Y.txt"] {
        let file = a_file(name);
        store.update(cx, |s, cx| s.add_paths(std::slice::from_ref(&file), cx));
        cx.run_until_parked();
    }
    store.update(cx, |s, cx| s.select_model("kestrel", cx));
    cx.run_until_parked();
    let x = store.read_with(cx, |s, _| s.attachments[0].local_id);
    store.update(cx, |s, cx| s.remove_attachment(x, cx));
    cx.run_until_parked();
    assert_eq!(sent_to(&asked, UploadTo::OpenWebUi), Vec::<String>::new());
    store.read_with(cx, |s, _| {
        let y = &s.attachments[0];
        assert_eq!(y.name, "Y.txt");
        assert!(y.can_retry(), "left out for Try Again");
    });
    // Try Again: the person sends it where the message goes now.
    let y = store.read_with(cx, |s, _| s.attachments[0].local_id);
    store.update(cx, |s, cx| s.retry_attachment(y, cx));
    cx.run_until_parked();
    assert_eq!(sent_to(&asked, UploadTo::OpenWebUi), vec!["Y.txt"]);
}

/// What the queue refuses is judged as what a send refuses is, once it is in a
/// box: a large picture is fitted, and a file over the limit goes in where another
/// is gone by then. In the chat shown, and after having been elsewhere.
#[gpui_kit::test]
fn a_file_the_queue_refuses_is_judged_again_in_its_box(cx: &mut TestAppContext) {
    const MIB: usize = 1024 * 1024;
    for elsewhere in [false, true] {
        for picture in [true, false] {
            let what = format!("picture: {picture}, elsewhere: {elsewhere}");
            let small: Converter = Arc::new(|_: &Path| Ok(vec![0; MIB]));
            let (daemon, store, gates) = budget_store_with(Some(small), cx);
            let seen = events(&store, cx);
            let (name, reason, limit) = match picture {
                true => ("Egret.png", "imagesTooLarge", PICTURES_BUDGET),
                false => ("Tide table.txt", "tooManyDocuments", 4),
            };
            let files = match picture {
                true => vec![a_picture(name, 12 * MIB)],
                false => vec![a_file("Moon phases.txt"), a_file(name)],
            };
            store.update(cx, |s, cx| s.add_paths(&files, cx));
            cx.run_until_parked();
            open_all_gates(&gates, cx);
            if !picture {
                store.update(cx, |s, cx| {
                    s.remove_attachment(s.attachments[0].local_id, cx)
                });
            }
            let mut used = store.update(cx, |s, cx| {
                let used = s.one_shot();
                assert!(s.take_turn(vec![], cx).is_some(), "not sent ({what})");
                used
            });
            let mut full =
                conduit_daemon::RpcError::new(conduit_protocol::ErrorCode::InvalidParams);
            for (key, value) in [
                ("reason", reason.to_string()),
                ("limit", limit.to_string()),
                ("fileId", format!("direct-local:held-{name}")),
            ] {
                full.args.insert(key.into(), value);
            }
            if elsewhere {
                open_chat(&store, "c-other", cx);
            }
            store.update(cx, |s, cx| {
                let refused = used.refused_with(&full).expect("not marked");
                match elsewhere {
                    true => s.keep_unsent(
                        DraftKey {
                            chat_id: Some("c-direct".into()),
                            folder_id: None,
                        },
                        "Look",
                        used,
                        cx,
                    ),
                    false => assert!(s.give_back(used, cx)),
                }
                s.file_refused(refused, cx);
            });
            cx.run_until_parked();
            let said = || {
                let seen = seen.lock().unwrap();
                let refused =
                    |e: &&ComposerEvent| matches!(e, ComposerEvent::DirectFileRefused { .. });
                seen.iter().filter(refused).count()
            };
            assert_eq!(said(), usize::from(elsewhere), "{what}");
            if elsewhere {
                open_chat(&store, "c-direct", cx);
            }
            open_all_gates(&gates, cx);
            let fitted = if picture { "Egret.jpg" } else { name };
            assert!(done(&store, fitted, cx), "not ready again ({what})");
            assert_eq!(said(), usize::from(elsewhere), "{what}");
            let held = format!("direct-local:held-{name}");
            assert!(released(&daemon).contains(&held), "{what}");
        }
    }
}

/// The chat's model was changed elsewhere as the message went out: nothing is wrong
/// with its file, which is held anew once it is in its box, with nothing to press.
#[gpui_kit::test]
fn a_file_held_for_the_model_before_is_held_anew_by_itself(cx: &mut TestAppContext) {
    const LISTS: &[(&str, &[&str])] = &[("c-direct", &[DIRECT])];
    for elsewhere in [false, true] {
        let (daemon, store, asked) = routed_store(LISTS, true, cx);
        let seen = events(&store, cx);
        open_chat(&store, "c-direct", cx);
        let notes = a_file("Tide table.txt");
        store.update(cx, |s, cx| s.add_paths(std::slice::from_ref(&notes), cx));
        cx.run_until_parked();
        let mut used = store.update(cx, |s, cx| {
            let used = s.one_shot();
            assert!(s.take_turn(vec![], cx).is_some(), "not sent");
            used
        });
        let mut other = conduit_daemon::RpcError::new(conduit_protocol::ErrorCode::Conflict);
        let held = "direct-local:held-Tide table.txt";
        other.args.insert("reason".into(), "heldForAnother".into());
        other.args.insert("fileId".into(), held.into());
        assert!(used.refused_with(&other).is_none(), "said to be refused");
        if elsewhere {
            open_chat(&store, "c-other", cx);
            let key = DraftKey {
                chat_id: Some("c-direct".into()),
                folder_id: None,
            };
            store.update(cx, |s, cx| s.keep_unsent(key, "Look", used, cx));
            cx.run_until_parked();
            open_chat(&store, "c-direct", cx);
        } else {
            store.update(cx, |s, cx| assert!(s.give_back(used, cx)));
            cx.run_until_parked();
        }
        assert_eq!(released(&daemon), [held], "elsewhere: {elsewhere}");
        assert_eq!(sent_to(&asked, UploadTo::Device).len(), 2);
        store.read_with(cx, |s, _| assert!(s.attachments[0].on_device()));
        let seen = seen.lock().unwrap();
        assert!(
            !seen.iter().any(|e| matches!(
                e,
                ComposerEvent::DirectFileRefused { .. }
                    | ComposerEvent::AttachmentFailed { .. }
                    | ComposerEvent::LeftOutForAnotherModel { .. }
            )),
            "elsewhere: {elsewhere}"
        );
    }
}

/// Tried again before it was judged, a file is what comes of that.
#[gpui_kit::test]
fn try_again_drops_a_refusal_not_judged_yet(cx: &mut TestAppContext) {
    let (_daemon, store, gates) = budget_store(cx);
    let notes = a_file("Tide table.txt");
    store.update(cx, |s, cx| s.add_paths(std::slice::from_ref(&notes), cx));
    cx.run_until_parked();
    open_all_gates(&gates, cx);
    store.update(cx, |s, cx| {
        let a = &mut s.attachments[0];
        a.refuse_away(UploadError {
            reason: Some("tooManyDocuments".into()),
            ..UploadError::manual("refused")
        });
        s.retry_attachment(s.attachments[0].local_id, cx);
        s.release_held(cx);
    });
    open_all_gates(&gates, cx);
    assert!(done(&store, "Tide table.txt", cx));
}

/// The account was switched before a message was refused for its file: that is let go
/// of, and named to nobody.
#[gpui_kit::test]
fn a_refused_file_of_the_last_account_is_not_named(cx: &mut TestAppContext) {
    const LISTS: &[(&str, &[&str])] = &[("c-direct", &[DIRECT])];
    for reason in ["heldFileGone", "tooManyDocuments"] {
        let (daemon, store, _asked) = routed_store(LISTS, true, cx);
        open_chat(&store, "c-direct", cx);
        let notes = a_file("Tide table.txt");
        store.update(cx, |s, cx| s.add_paths(std::slice::from_ref(&notes), cx));
        cx.run_until_parked();
        let mut used = store.update(cx, |s, cx| {
            let used = s.one_shot();
            assert!(s.take_turn(vec![], cx).is_some(), "not sent");
            used
        });
        let mut refusal = conduit_daemon::RpcError::new(conduit_protocol::ErrorCode::Conflict);
        let held = "direct-local:held-Tide table.txt";
        refusal.args.insert("reason".into(), reason.into());
        refusal.args.insert("fileId".into(), held.into());
        let refused = used.refused_with(&refusal).expect("not marked");
        store.update(cx, |s, cx| s.reset(cx));
        cx.run_until_parked();
        let seen = events(&store, cx);
        store.update(cx, |s, cx| s.file_refused(refused, cx));
        cx.run_until_parked();
        assert_eq!(*seen.lock().unwrap(), [], "{reason}");
        let let_go = released(&daemon).contains(&held.to_string());
        assert_eq!(let_go, reason != "heldFileGone", "{reason}");
    }
}

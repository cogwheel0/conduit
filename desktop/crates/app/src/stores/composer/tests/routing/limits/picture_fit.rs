//! A picture over what the message's pictures may weigh is turned into a
//! JPEG before it is refused.

use super::*;

const MIB: usize = 1024 * 1024;

/// Turns every picture into `size` bytes, and counts how often.
fn jpegs_of(size: usize) -> (Converter, Arc<Mutex<Vec<Option<String>>>>) {
    let made: Arc<Mutex<Vec<Option<String>>>> = Arc::default();
    let log = made.clone();
    let convert: Converter = Arc::new(move |path: &Path| {
        assert!(path.exists(), "nothing to read");
        let ext = path.extension().map(|e| e.to_string_lossy().to_string());
        log.lock().unwrap().push(ext);
        Ok(vec![1; size])
    });
    (convert, made)
}

/// The core's refusal for what the pictures weigh together, over `limit` MB.
fn over(limit: usize) -> UploadError {
    UploadError {
        reason: Some("imagesTooLarge".into()),
        limit: Some((limit * MIB) as u64),
        ..UploadError::manual("imagesTooLarge")
    }
}

/// The reasons files were refused for.
fn refusals(seen: &Arc<Mutex<Vec<ComposerEvent>>>) -> Vec<String> {
    let reason = |e: &ComposerEvent| match e {
        ComposerEvent::DirectFileRefused { reason, .. } => Some(reason.clone()),
        _ => None,
    };
    seen.lock().unwrap().iter().filter_map(reason).collect()
}

#[gpui_kit::test]
fn a_picture_over_the_budget_goes_as_a_jpeg_that_fits(cx: &mut TestAppContext) {
    let (convert, made) = jpegs_of(3 * MIB);
    let (_daemon, store, gates) = budget_store_with(Some(convert), cx);
    let seen = events(&store, cx);
    let heron = a_picture("Heron.png", 12 * MIB);
    let egret = a_picture("Egret.png", 12 * MIB);
    store.update(cx, |s, cx| s.add_paths(&[heron, egret], cx));
    cx.run_until_parked();
    open_all_gates(&gates, cx);
    assert!(done(&store, "Heron.png", cx), "the first is kept as it was");
    assert!(done(&store, "Egret.jpg", cx), "not sent as a JPEG");
    store.read_with(cx, |s, _| {
        let egret = &s.attachments[1];
        assert_eq!(egret.size, 3 * MIB as u64);
        assert_eq!(egret.content_type.as_deref(), Some("image/jpeg"));
    });
    assert_eq!(*made.lock().unwrap(), [Some("png".to_string())]);
    assert_eq!(refusals(&seen), Vec::<String>::new());
}

/// A JPEG that is no smaller, or does not fit either: refused once, with the
/// picture as it was added; alone over the budget, it says so. A WebP is not
/// converted.
#[gpui_kit::test]
fn a_picture_whose_jpeg_does_not_fit_is_refused_as_it_was(cx: &mut TestAppContext) {
    let cases = [
        ("Egret.png", 12, 10, "imagesTooLarge", 1),
        ("Egret.png", 9, 9, "imagesTooLarge", 1),
        ("Egret.png", 25, 22, "fileTooLarge", 1),
        ("Egret.png", 25, 10, "imagesTooLarge", 1),
        ("Egret.webp", 12, 1, "imagesTooLarge", 0),
        ("Egret.webp", 25, 1, "fileTooLarge", 0),
    ];
    for (name, size, jpeg, reason, conversions) in cases {
        let (convert, made) = jpegs_of(jpeg * MIB);
        let (_daemon, store, gates) = budget_store_with(Some(convert), cx);
        let seen = events(&store, cx);
        let heron = a_picture("Heron.png", 12 * MIB);
        let egret = a_picture(name, size * MIB);
        store.update(cx, |s, cx| s.add_paths(&[heron, egret], cx));
        cx.run_until_parked();
        open_all_gates(&gates, cx);
        assert_eq!(refusals(&seen), [reason], "{name} {size} {jpeg}");
        assert_eq!(made.lock().unwrap().len(), conversions, "{name} {size}");
        store.read_with(cx, |s, _| {
            let egret = &s.attachments[1];
            assert!(egret.failed() && egret.can_retry());
            assert_eq!(
                (egret.name.as_str(), egret.size),
                (name, (size * MIB) as u64)
            );
        });
    }
}

/// The picture beside it removed while it is converted: it goes as it was
/// added.
#[gpui_kit::test]
fn a_picture_with_room_again_while_converting_goes_as_it_was(cx: &mut TestAppContext) {
    let (convert, _) = jpegs_of(3 * MIB);
    let (_daemon, store, gates) = budget_store_with(Some(convert), cx);
    let heron = a_picture("Heron.png", 12 * MIB);
    let egret = a_picture("Egret.png", 12 * MIB);
    store.update(cx, |s, cx| s.add_paths(&[heron, egret], cx));
    cx.run_until_parked();
    open_gate(&gates, "Heron.png", cx);
    // Its refusal is given below, to act before the conversion ends: the
    // upload's own answer never comes.
    let _unanswered = std::mem::take(&mut *gates.lock().unwrap());
    store.update(cx, |s, cx| {
        let (heron, egret) = (s.attachments[0].local_id, s.attachments[1].local_id);
        s.upload_failed(egret, over(20), cx);
        assert_eq!(s.attachments[1].state, UploadState::Converting);
        s.remove_attachment(heron, cx);
    });
    cx.run_until_parked();
    open_all_gates(&gates, cx);
    assert!(done(&store, "Egret.png", cx), "converted though it fits");
}

/// Refused again while it is converted, for less: only the last conversion
/// counts, whichever ends first (each run has its own order).
#[gpui_kit::test(iterations = 10)]
fn a_conversion_begun_before_the_last_does_not_count(cx: &mut TestAppContext) {
    let (convert, made) = jpegs_of(10 * MIB);
    let (_daemon, store, gates) = budget_store_with(Some(convert), cx);
    let seen = events(&store, cx);
    let egret = a_picture("Egret.png", 12 * MIB);
    store.update(cx, |s, cx| s.add_paths(&[egret], cx));
    cx.run_until_parked();
    let _unanswered = std::mem::take(&mut *gates.lock().unwrap());
    store.update(cx, |s, cx| {
        let egret = s.attachments[0].local_id;
        s.upload_failed(egret, over(11), cx);
        s.upload_failed(egret, over(5), cx);
    });
    cx.run_until_parked();
    open_all_gates(&gates, cx);
    assert_eq!(made.lock().unwrap().len(), 2);
    assert_eq!(refusals(&seen), ["fileTooLarge"]);
    store.read_with(cx, |s, _| assert_eq!(s.attachments[0].name, "Egret.png"));
}

/// Another model is chosen while a picture is converted for the one before, which
/// takes less: that one's limit is not held against it.
#[gpui_kit::test]
fn a_picture_converted_for_the_model_before_is_judged_again(cx: &mut TestAppContext) {
    let (convert, made) = jpegs_of(10 * MIB);
    let (_daemon, store, gates) = budget_store_with(Some(convert), cx);
    let seen = events(&store, cx);
    let egret = a_picture("Egret.png", 12 * MIB);
    store.update(cx, |s, cx| s.set_mention(Some(summary(APPLE, false)), cx));
    cx.run_until_parked();
    store.update(cx, |s, cx| s.add_paths(&[egret], cx));
    cx.run_until_parked();
    let _unanswered = std::mem::take(&mut *gates.lock().unwrap());
    store.update(cx, |s, cx| {
        s.upload_failed(s.attachments[0].local_id, over(5), cx);
        s.set_mention(None, cx);
        assert!(s.files() == Files::Device, "where it goes is known at once");
        assert_eq!(s.attachments[0].state, UploadState::Converting);
    });
    cx.run_until_parked();
    open_all_gates(&gates, cx);
    assert_eq!(made.lock().unwrap().len(), 1);
    assert_eq!(refusals(&seen), Vec::<String>::new());
    assert!(done(&store, "Egret.png", cx), "it fits this model as it is");
}

/// What happens to the draft of a picture that became a JPEG.
#[derive(Clone, Copy, Debug)]
enum Then {
    /// The picture's copy, begun as it was added, is there.
    Picture,
    /// The JPEG's copy is there, or could not be made.
    Jpeg(bool),
    /// The account's rule makes the chat a temporary one.
    Temporary,
}

type Told = futures::channel::oneshot::Sender<bool>;

/// `disk`'s copies of files; of each of `names` it is told by the test whether
/// it was made.
fn told_copies(disk: &Disk, names: [&'static str; 2]) -> (Copies, [Option<Told>; 2]) {
    let copies = disk.copies();
    let (keep, read) = (copies.keep, copies.read);
    let (one, waits_one) = futures::channel::oneshot::channel::<bool>();
    let (two, waits_two) = futures::channel::oneshot::channel::<bool>();
    let waits = Mutex::new([Some(waits_one), Some(waits_two)]);
    let keep = Box::new(
        move |key, of: String, bytes| -> std::pin::Pin<Box<dyn Future<Output = _> + Send>> {
            let at = names.iter().position(|name| *name == of);
            let wait = at.map(|at| waits.lock().unwrap()[at].take().expect("copied once"));
            let kept = keep(key, of, bytes);
            Box::pin(async move {
                if let Some(wait) = wait
                    && !wait.await.unwrap_or(false)
                {
                    return None;
                }
                kept.await
            })
        },
    );
    (Copies { keep, read }, [Some(one), Some(two)])
}

/// Two pictures of 12 MB, the second of which goes as a JPEG of 3 MB, over the
/// drafts of `disk`. The test tells when Egret's copies are there.
fn egret_as_jpeg(
    disk: &Disk,
    cx: &mut TestAppContext,
) -> (FakeDaemon, Entity<ComposerStore>, [Option<Told>; 2]) {
    let (convert, _) = jpegs_of(3 * MIB);
    let (copies, told) = told_copies(disk, ["Egret.png", "Egret.jpg"]);
    let (daemon, store, gates) = budget_store_over(Some((disk, copies)), Some(convert), cx);
    let heron = a_picture("Heron.png", 12 * MIB);
    let egret = a_picture("Egret.png", 12 * MIB);
    store.update(cx, |s, cx| s.add_paths(&[heron, egret], cx));
    cx.run_until_parked();
    open_all_gates(&gates, cx);
    assert!(done(&store, "Egret.jpg", cx), "not sent as a JPEG");
    (daemon, store, told)
}

/// How often the copy of the picture as it was added was given back.
fn picture_given_back(daemon: &FakeDaemon) -> usize {
    let calls = daemon.calls::<methods::FilesReleaseHeld>();
    let ids = calls.iter().flat_map(|c| c["ids"].as_array().unwrap());
    ids.filter(|id| id.as_str().unwrap().ends_with("-Egret.png"))
        .count()
}

/// The picture's copy goes only once a draft without it is stored: not while a
/// save that names it is under way, nor where the one with the JPEG is refused.
#[gpui_kit::test]
fn the_pictures_copy_stays_while_a_draft_may_name_it(cx: &mut TestAppContext) {
    for refused in [false, true] {
        let disk = Disk::default();
        let (daemon, _store, mut told) = egret_as_jpeg(&disk, cx);
        let saves = daemon.hold::<methods::DraftsSave>();
        for copy in &mut told {
            copy.take().unwrap().send(true).unwrap();
            cx.run_until_parked();
        }
        assert_eq!(picture_given_back(&daemon), 0, "while a save is under way");
        if refused {
            daemon.on::<methods::DraftsSave>(|_| {
                Ok(serde_json::json!({"text": "", "stored": false}))
            });
        }
        saves.release();
        cx.run_until_parked();
        assert_eq!(picture_given_back(&daemon), usize::from(!refused));
    }
}

/// The JPEG is what a restart brings back once it has a copy; until then, and
/// where it gets none, the picture as it was added: whole, and in whatever order
/// things end.
#[gpui_kit::test]
fn a_restart_brings_back_the_jpeg_or_the_picture(cx: &mut TestAppContext) {
    use Then::*;
    const PICTURE: (&str, usize) = ("Egret.png", 12 * MIB);
    const JPEG: (&str, usize) = ("Egret.jpg", 3 * MIB);
    let cases: [(&[Then], (&str, usize)); 9] = [
        (&[Picture], PICTURE),
        (&[Picture, Jpeg(true)], JPEG),
        (&[Jpeg(true), Picture], JPEG),
        (&[Jpeg(true)], JPEG),
        (&[Picture, Jpeg(false)], PICTURE),
        (&[Jpeg(false), Picture], PICTURE),
        (&[Picture, Temporary, Jpeg(true)], PICTURE),
        (&[Temporary, Picture, Jpeg(true)], PICTURE),
        (&[Picture, Jpeg(true), Temporary], JPEG),
    ];
    for (then, (name, size)) in cases {
        let disk = Disk::default();
        let (daemon, store, mut told) = egret_as_jpeg(&disk, cx);
        for step in then {
            match *step {
                Picture => told[0].take().unwrap().send(true).unwrap(),
                Jpeg(made) => told[1].take().unwrap().send(made).unwrap(),
                Temporary => store.update(cx, |s, cx| {
                    s.temporary = true;
                    cx.notify();
                }),
            }
            cx.run_until_parked();
        }

        let drafted = disk.items("c-direct").remove(1).file.unwrap();
        let kept = drafted.kept.unwrap_or_else(|| panic!("no copy: {then:?}"));
        assert_eq!(drafted.name, name, "{then:?}");
        let bytes = disk.kept.lock().unwrap()[&kept].len();
        assert_eq!(bytes, size, "{then:?}");
        // The picture's copy is given back once the draft has the JPEG's.
        let both = (name, size) == JPEG && then.iter().any(|t| matches!(t, Picture));
        assert_eq!(picture_given_back(&daemon), usize::from(both), "{then:?}");

        let (_daemon, store, gates) = budget_store_over(Some((&disk, disk.copies())), None, cx);
        open_all_gates(&gates, cx);
        store.read_with(cx, |s, _| {
            let egret = &s.attachments[1];
            assert_eq!(egret.name, name, "{then:?}");
            let back = egret.bytes.as_ref().map(|b| b.len());
            assert_eq!(back, Some(size), "{then:?}");
        });
    }
}

/// The app quits once the JPEG has its copy and the picture as it was added has
/// not: that one is waited for where the draft names the picture, as in a chat
/// that became temporary, and takes no JPEG's place.
#[gpui_kit::test]
fn a_quit_waits_for_the_pictures_copy_where_the_draft_names_it(cx: &mut TestAppContext) {
    let cases = [(true, "Egret.png", 12 * MIB), (false, "Egret.jpg", 3 * MIB)];
    for (temporary, name, size) in cases {
        let disk = Disk::default();
        let (_daemon, store, [picture, jpeg]) = egret_as_jpeg(&disk, cx);
        store.update(cx, |s, cx| {
            s.temporary = temporary;
            cx.notify();
        });
        cx.run_until_parked();
        jpeg.unwrap().send(true).unwrap();
        cx.run_until_parked();
        let quit = store.update(cx, |s, cx| s.save_on_quit("", cx));
        // Its own tasks store nothing any more.
        drop(store);
        let _ = picture.unwrap().send(true);
        let quit = futures::future::join_all(quit);
        for saved in cx.foreground_executor().block_test(quit) {
            saved.unwrap();
        }
        let drafted = disk.items("c-direct").remove(1).file.unwrap();
        assert_eq!(drafted.name, name);
        let kept = drafted.kept.expect("stored without its copy");
        assert_eq!(disk.kept.lock().unwrap()[&kept].len(), size, "{name}");
    }
}

/// In a chat that became temporary the draft names the picture as it was added.
/// The save that says so is refused, and its copy is there all the same as the
/// app quits.
#[gpui_kit::test]
fn the_pictures_copy_stays_though_its_save_is_refused(cx: &mut TestAppContext) {
    let disk = Disk::default();
    let (daemon, store, [picture, jpeg]) = egret_as_jpeg(&disk, cx);
    store.update(cx, |s, cx| {
        s.temporary = true;
        cx.notify();
    });
    cx.run_until_parked();
    jpeg.unwrap().send(true).unwrap();
    cx.run_until_parked();
    daemon.on::<methods::DraftsSave>(|_| Ok(serde_json::json!({"text": "", "stored": false})));
    picture.unwrap().send(true).unwrap();
    cx.run_until_parked();
    assert_eq!(
        picture_given_back(&daemon),
        0,
        "nothing else has the picture"
    );

    disk.answer_drafts(&daemon);
    let quit = store.update(cx, |s, cx| s.save_on_quit("", cx));
    let quit = futures::future::join_all(quit);
    for saved in cx.foreground_executor().block_test(quit) {
        saved.unwrap();
    }
    let drafted = disk.items("c-direct").remove(1).file.unwrap();
    assert_eq!(drafted.name, "Egret.png");
    let kept = drafted.kept.expect("stored without its copy");
    assert_eq!(disk.kept.lock().unwrap()[&kept].len(), 12 * MIB);
}

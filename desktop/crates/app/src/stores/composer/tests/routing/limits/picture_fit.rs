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
    let refusal = UploadError {
        reason: Some("imagesTooLarge".into()),
        limit: Some(PICTURES_BUDGET),
        ..UploadError::manual("imagesTooLarge")
    };
    store.update(cx, |s, cx| {
        let (heron, egret) = (s.attachments[0].local_id, s.attachments[1].local_id);
        s.upload_failed(egret, refusal, cx);
        assert_eq!(s.attachments[1].state, UploadState::Converting);
        s.remove_attachment(heron, cx);
    });
    cx.run_until_parked();
    open_all_gates(&gates, cx);
    assert!(done(&store, "Egret.png", cx), "converted though it fits");
}

/// `disk`'s copies; the one of `name` is told of once the test says so.
fn slow_copy(disk: &Disk, name: &'static str) -> (Copies, futures::channel::oneshot::Sender<()>) {
    let (tx, rx) = futures::channel::oneshot::channel::<()>();
    let (rx, copies) = (Mutex::new(Some(rx)), disk.copies());
    let keep = copies.keep;
    let keep = Box::new(
        move |key, of: String, bytes| -> std::pin::Pin<Box<dyn Future<Output = _> + Send>> {
            let wait = (of == name).then(|| rx.lock().unwrap().take().expect("copied once"));
            let kept = keep(key, of, bytes);
            Box::pin(async move {
                if let Some(wait) = wait {
                    let _ = wait.await;
                }
                kept.await
            })
        },
    );
    let read = copies.read;
    (Copies { keep, read }, tx)
}

/// Egret as the draft has it: its name and what its copy holds.
fn drafted(disk: &Disk) -> (String, Option<usize>) {
    let egret = disk.items("c-direct").remove(1).file.unwrap();
    let kept = disk.kept.lock().unwrap();
    let size = egret.kept.map(|name| kept[&name].len());
    (egret.name, size)
}

/// Adds two pictures over the budget: the second goes as a JPEG of 3 MB.
fn add_two(store: &Entity<ComposerStore>, gates: &NamedGates, cx: &mut TestAppContext) {
    let heron = a_picture("Heron.png", 12 * MIB);
    let egret = a_picture("Egret.png", 12 * MIB);
    store.update(cx, |s, cx| s.add_paths(&[heron, egret], cx));
    cx.run_until_parked();
    open_all_gates(gates, cx);
    assert!(done(store, "Egret.jpg", cx), "not sent as a JPEG");
}

/// Whether Egret is back after a restart as `name`, `size` bytes long.
fn back_as(disk: &Disk, name: &str, size: usize, cx: &mut TestAppContext) {
    let (_daemon, store, gates) = budget_store_over(Some((disk, disk.copies())), None, cx);
    open_all_gates(&gates, cx);
    store.read_with(cx, |s, _| {
        let egret = &s.attachments[1];
        assert_eq!(egret.name, name);
        assert_eq!(egret.bytes.as_ref().map(|b| b.len()), Some(size));
    });
}

/// What the store gave back to the daemon that ends in `name`.
fn given_back(daemon: &FakeDaemon, name: &str) -> usize {
    let calls = daemon.calls::<methods::FilesReleaseHeld>();
    let ids = calls.iter().flat_map(|c| c["ids"].as_array().unwrap());
    ids.filter(|id| id.as_str().unwrap().ends_with(name))
        .count()
}

/// The draft keeps the JPEG, not the picture it was made of.
#[gpui_kit::test]
fn a_restart_brings_back_the_jpeg(cx: &mut TestAppContext) {
    let disk = Disk::default();
    let (convert, _) = jpegs_of(3 * MIB);
    let copies = Some((&disk, disk.copies()));
    let (daemon, store, gates) = budget_store_over(copies, Some(convert), cx);
    add_two(&store, &gates, cx);
    assert_eq!(drafted(&disk), ("Egret.jpg".into(), Some(3 * MIB)));
    assert_eq!(given_back(&daemon, "-Egret.png"), 1, "its copy stays");
    back_as(&disk, "Egret.jpg", 3 * MIB, cx);
}

/// The copy of the picture as it was added is told of last: it is given back.
#[gpui_kit::test]
fn a_copy_from_before_that_ends_late_does_not_win(cx: &mut TestAppContext) {
    let disk = Disk::default();
    let (convert, _) = jpegs_of(3 * MIB);
    let (copies, ends) = slow_copy(&disk, "Egret.png");
    let (daemon, store, gates) = budget_store_over(Some((&disk, copies)), Some(convert), cx);
    add_two(&store, &gates, cx);
    let _ = ends.send(());
    cx.run_until_parked();
    assert_eq!(drafted(&disk), ("Egret.jpg".into(), Some(3 * MIB)));
    assert_eq!(given_back(&daemon, "-Egret.png"), 1, "its copy stays");
    back_as(&disk, "Egret.jpg", 3 * MIB, cx);
}

/// Until the JPEG has a copy, the draft has the picture as it was added, whole.
#[gpui_kit::test]
fn a_restart_before_the_jpeg_is_copied_brings_back_the_picture(cx: &mut TestAppContext) {
    let disk = Disk::default();
    let (convert, _) = jpegs_of(3 * MIB);
    let (copies, _never) = slow_copy(&disk, "Egret.jpg");
    let (daemon, store, gates) = budget_store_over(Some((&disk, copies)), Some(convert), cx);
    add_two(&store, &gates, cx);
    assert_eq!(drafted(&disk), ("Egret.png".into(), Some(12 * MIB)));
    assert_eq!(given_back(&daemon, "-Egret.png"), 0);
    back_as(&disk, "Egret.png", 12 * MIB, cx);
}

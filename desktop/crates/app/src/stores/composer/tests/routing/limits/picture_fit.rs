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

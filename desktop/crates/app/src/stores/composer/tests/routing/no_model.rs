//! Files added before there is a model.

use super::*;

/// The daemon's answers to a window without a model, where the account may add
/// files or not. `c-owui` and `c-direct` have a model.
fn no_model_store(
    allowed: bool,
    cx: &mut TestAppContext,
) -> (FakeDaemon, Entity<ComposerStore>, UploadLog) {
    const LISTS: &[(&str, &[&str])] = &[("c-owui", &["kestrel"]), ("c-direct", &[DIRECT])];
    let (daemon, store, asked) = routed_store(LISTS, true, cx);
    let with_model = verdicts(None);
    daemon.on::<methods::ComposerOptions>(move |asked| match asked["modelId"].as_str() {
        Some(_) => with_model(asked),
        None => Ok(json!({
            "attachments": {"files": allowed, "images": allowed},
            "attachmentRoute": {"destination": "pending", "sendRefusal": "noModel"},
        })),
    });
    (daemon, store, asked)
}

fn drop_and_paste(store: &Entity<ComposerStore>, cx: &mut TestAppContext) {
    let notes = a_file("Tide table.txt");
    let png = Image::from_bytes(ImageFormat::Png, b"\x89PNG\r\n\x1a\nxxxx".to_vec());
    store.update(cx, |s, cx| {
        s.add_paths(std::slice::from_ref(&notes), cx);
        s.add_image(&png, cx);
    });
    cx.run_until_parked();
}

/// Files dropped and pasted wait, shown so, and go once a model is chosen in
/// their own chat: not for one of another chat opened meanwhile.
#[gpui_kit::test]
fn files_wait_for_a_model_of_their_own_chat(cx: &mut TestAppContext) {
    for (own, other) in [
        (None, "c-owui"),
        (None, "c-direct"),
        (Some("c-none"), "c-owui"),
        (Some("c-none"), "c-direct"),
    ] {
        let (_daemon, store, asked) = no_model_store(true, cx);
        // Opened before, as its answers may be kept.
        open_chat(&store, other, cx);
        let back = |cx: &mut TestAppContext| {
            store.update(cx, |s, cx| s.switch_draft(Some(key(own)), "", cx));
            cx.run_until_parked();
        };
        back(cx);
        store.read_with(cx, |s, _| assert!(s.takes_files(), "the + menu"));
        drop_and_paste(&store, cx);
        let waits = |cx: &mut TestAppContext| {
            store.read_with(cx, |s, _| {
                assert_eq!(s.attachments.len(), 2);
                assert!(s.attachments.iter().all(|a| a.waiting()));
            });
        };
        waits(cx);
        open_chat(&store, other, cx);
        store.read_with(cx, |s, _| {
            assert!(s.next_model().is_some());
            assert!(s.attachments.is_empty());
        });
        assert!(asked.lock().unwrap().is_empty(), "went with {other}");
        back(cx);
        waits(cx);
        assert!(asked.lock().unwrap().is_empty(), "went on the way back");
        store.update(cx, |s, cx| s.set_mention(Some(model("kestrel", "K")), cx));
        cx.run_until_parked();
        assert_eq!(sent_to(&asked, UploadTo::OpenWebUi).len(), 2);
    }
}

/// An account that may add none is told so at once, however they came.
#[gpui_kit::test]
fn files_are_refused_where_the_account_may_add_none(cx: &mut TestAppContext) {
    let (_daemon, store, asked) = no_model_store(false, cx);
    open_chat(&store, "c-none", cx);
    let seen = events(&store, cx);
    store.read_with(cx, |s, _| assert!(!s.takes_files(), "the + menu"));
    drop_and_paste(&store, cx);
    let told = (seen.lock().unwrap().iter())
        .filter(|e| **e == ComposerEvent::FilesNotAllowed)
        .count();
    assert_eq!(told, 2);
    assert!(store.read_with(cx, |s, _| s.attachments.is_empty()));
    assert!(asked.lock().unwrap().is_empty());
}

/// Taken before the options are there, files are refused once those say that the
/// account may add none.
#[gpui_kit::test]
fn files_taken_too_early_are_refused_with_the_options(cx: &mut TestAppContext) {
    for allowed in [true, false] {
        let (daemon, store, asked) = no_model_store(allowed, cx);
        let options = daemon.hold::<methods::ComposerOptions>();
        open_chat(&store, "c-none", cx);
        drop_and_paste(&store, cx);
        store.read_with(cx, |s, _| assert_eq!(s.attachments.len(), 2));
        let seen = events(&store, cx);
        options.release();
        cx.run_until_parked();
        let told = (seen.lock().unwrap().iter())
            .filter(|e| **e == ComposerEvent::FilesNotAllowed)
            .count();
        assert_eq!(told, usize::from(!allowed), "allowed: {allowed}");
        let kept = store.read_with(cx, |s, _| s.attachments.len());
        assert_eq!(kept, if allowed { 2 } else { 0 });
        assert!(asked.lock().unwrap().is_empty());
    }
}

/// A chat whose own model is gone sends, for the daemon to say so. While a file
/// waits for a model Send can't, and says the same, until there is one.
#[gpui_kit::test]
fn a_file_waits_in_a_chat_whose_model_is_gone(cx: &mut TestAppContext) {
    let (daemon, store, _) = no_model_store(true, cx);
    daemon.returns::<methods::ModelsRefresh>(conduit_protocol::NoResult {});
    open_chat(&store, "c-none", cx);
    let l10n = crate::l10n::L10n::new("en");
    let seen = events(&store, cx);
    let said = || {
        let seen = std::mem::take(&mut *seen.lock().unwrap());
        (seen.iter())
            .filter_map(|e| crate::views::chat::composer::composer_notice(&l10n, e))
            .collect::<Vec<_>>()
    };
    store.update(cx, |s, cx| {
        assert!(s.can_name_model() && !s.uploading());
        s.ask_list_again(true, cx);
    });
    assert!(said().is_empty(), "without a file");
    drop_and_paste(&store, cx);
    said();
    store.update(cx, |s, cx| {
        assert!(s.uploading());
        s.ask_list_again(false, cx);
    });
    assert!(said().is_empty(), "with nothing to send");
    store.update(cx, |s, cx| s.ask_list_again(true, cx));
    assert_eq!(said(), [l10n.chat_backend_model_unavailable()]);
    store.update(cx, |s, cx| s.models_changed(cx));
    cx.run_until_parked();
    store.read_with(cx, |s, _| assert!(s.said_no_model, "still none"));
}

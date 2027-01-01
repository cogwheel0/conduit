//! The message box before there is a model.

use super::*;
use crate::stores::composer::{Attachment, ComposerEvent, NoModel, UploadState};

/// With no model the + menu offers files, one added waits, and Send, by the
/// keyboard and by a click, says that a model is needed instead of nothing.
#[gpui_kit::test]
fn a_file_waits_and_send_says_a_model_is_needed(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    daemon.returns::<conduit_protocol::methods::ModelsRefresh>(conduit_protocol::NoResult {});
    daemon.on::<conduit_protocol::methods::ComposerOptions>(|_| {
        Ok(serde_json::json!({
            "attachments": {"files": true, "images": true},
            "attachmentRoute": {"destination": "pending", "sendRefusal": "noModel"},
        }))
    });
    let (view, cx, sent) = composer_on(daemon.clone(), cx);
    // One to choose, none chosen.
    daemon.returns::<conduit_protocol::methods::ModelsList>(conduit_protocol::ModelList {
        models: vec![
            serde_json::from_value(serde_json::json!({"id": "k", "name": "Kestrel"})).unwrap(),
        ],
        ..Default::default()
    });
    let store = view.read_with(cx, |c, _| c.composer.clone());
    store.update(cx, |s, cx| s.switch_new_chat(None, false, false, "", cx));
    cx.run_until_parked();
    let attach = format!("{}\u{2026}", L10n::new("en").desktop_attach_files());
    let rows = cx.update(|window, cx| view.read(cx).plus_rows(window, cx));
    assert!(rows.iter().any(
        |row| matches!(row, PlusRow::Item { label, disabled: false, .. } if *label == attach)
    ));

    let mut waits = Attachment::uploaded_for_test(0, "Tide table.txt", "file-tide");
    waits.state = UploadState::Reading;
    store.update(cx, |s, cx| s.adopt_attachments(vec![waits], cx));

    let said: Rc<RefCell<usize>> = Rc::default();
    cx.update(|_, cx| {
        let said = said.clone();
        cx.subscribe(&store, move |_, e: &ComposerEvent, _| {
            if matches!(e, ComposerEvent::NoModelChosen(NoModel::NotChosen)) {
                *said.borrow_mut() += 1;
            }
        })
        .detach();
    });
    cx.simulate_input("When is high water?");
    cx.simulate_keystrokes("enter");
    cx.run_until_parked();
    assert_eq!(*said.borrow(), 1, "by the keyboard");
    cx.update(|window, cx| window.draw(cx).clear(cx));
    let send = cx.debug_bounds("composer-send").expect("Send is drawn");
    cx.simulate_click(send.center(), Default::default());
    cx.run_until_parked();
    assert_eq!(*said.borrow(), 2, "by a click");
    assert!(sent.borrow().is_empty(), "sent without a model");
}

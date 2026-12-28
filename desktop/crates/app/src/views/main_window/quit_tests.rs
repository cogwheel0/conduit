//! What was typed last, as the app quits or its window goes.

use conduit_protocol::{Draft, methods};
use gpui_kit::{Entity, TestAppContext, VisualTestContext};

use super::*;
use crate::stores::rpc::fake::FakeDaemon;

fn typed<'a>(
    words: &str,
    cx: &'a mut TestAppContext,
) -> (FakeDaemon, Entity<MainWindow>, &'a mut VisualTestContext) {
    let daemon = FakeDaemon::new();
    daemon.returns::<methods::DraftsGet>(Draft::default());
    daemon.returns::<methods::DraftsSave>(Draft::default());
    let (stores, view, vcx) = super::chat_menu_tests::bench(&daemon, cx);
    vcx.update(|_, cx| {
        crate::install_state_for_test(stores.clone(), cx);
        cx.global_mut::<crate::AppState>().main_view = Some(view.clone());
    });
    stores.navigation.update(vcx, |n, cx| n.new_chat(false, cx));
    vcx.run_until_parked();
    let composer = view.read_with(vcx, |v, cx| v.chat_pane.read(cx).composer.clone());
    composer.update_in(vcx, |c, window, cx| {
        c.set_text(words, window, cx);
        c.text_changed(cx);
    });
    assert!(saved(&daemon).is_none(), "typing has not stopped yet");
    (daemon, view, vcx)
}

fn saved(daemon: &FakeDaemon) -> Option<String> {
    let last = daemon.calls::<methods::DraftsSave>().pop()?;
    Some(last["text"].as_str().unwrap().to_string())
}

/// By the hook that every way to quit ends in, before the daemon stops.
#[gpui_kit::test]
fn the_words_typed_last_are_saved_as_the_app_quits(cx: &mut TestAppContext) {
    let (daemon, _view, vcx) = typed("Plant the beans first", cx);
    vcx.update(|_, cx| {
        cx.on_app_quit(|cx| {
            crate::stop_on_quit(cx);
            async {}
        })
        .detach();
    });
    vcx.cx.update(|cx| cx.shutdown());
    assert_eq!(saved(&daemon).as_deref(), Some("Plant the beans first"));
}

/// A daemon that does not answer holds the quit for a moment only.
#[gpui_kit::test]
fn a_quit_never_hangs_on_a_save(cx: &mut TestAppContext) {
    let (daemon, _view, vcx) = typed("Plant the beans first", cx);
    let _held = daemon.hold::<methods::DraftsSave>();
    vcx.update(|_, cx| crate::stop_on_quit(cx));
    assert_eq!(saved(&daemon).as_deref(), Some("Plant the beans first"));
}

#[gpui_kit::test]
fn the_words_typed_last_are_saved_as_the_window_goes(cx: &mut TestAppContext) {
    let (daemon, _view, vcx) = typed("Plant the beans first", cx);
    vcx.update(|_, cx| crate::desktop::main_should_close(cx));
    vcx.run_until_parked();
    assert_eq!(saved(&daemon).as_deref(), Some("Plant the beans first"));
}

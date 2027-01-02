use std::sync::mpsc::Receiver;

use conduit_protocol::{Draft, methods};
use gpui_kit::{Entity, TestAppContext, VisualTestContext};

use super::super::chat_menu_tests::{bench_on_a_chat, chats, redraw};
use super::*;
use crate::AppState;
use crate::stores::dictation::DictationStore;
use crate::stores::navigation::AreaItem;
use crate::stores::rpc::fake::FakeDaemon;
use crate::views::notes::pane::NotePane;
use crate::views::notes::pane::tests::bench::detail;
use crate::views::notes::recorder::RecorderEvent;
use crate::voice::session::WorkerMsg;

#[derive(Clone, Copy, Debug)]
enum Closes {
    Button,
    /// ⌘W.
    Key,
    /// With "Close to menu bar" on, the window only hides.
    ToMenuBar,
}

fn ways() -> Vec<Closes> {
    let mut ways = vec![Closes::Button, Closes::Key];
    if cfg!(target_os = "macos") {
        ways.push(Closes::ToMenuBar);
    }
    ways
}

fn close(how: Closes, vcx: &mut VisualTestContext) {
    match how {
        Closes::Key => vcx.dispatch_action(crate::actions::CloseWindow),
        Closes::Button | Closes::ToMenuBar => vcx.update(|window, cx| {
            let hides = matches!(how, Closes::ToMenuBar);
            let settings = cx.global::<AppState>().settings.clone();
            settings.update(cx, |s, cx| {
                s.set_desktop(|d| d.close_to_menu_bar = hides, cx)
            });
            let closes = crate::desktop::main_should_close(cx);
            assert_eq!(closes, !hides);
            if closes {
                window.remove_window();
            }
        }),
    }
    vcx.cx.run_until_parked();
}

fn stopped(told: &Receiver<WorkerMsg>) -> bool {
    told.try_iter().any(|told| matches!(told, WorkerMsg::Stop))
}

fn hears(dictation: &Entity<DictationStore>, words: &str, last: bool, vcx: &mut VisualTestContext) {
    let cx = &mut vcx.cx;
    dictation.update(cx, |d, cx| d.hears_for_test(words, last, cx));
    cx.run_until_parked();
}

/// A chat with "Buy" in its box, which dictates: "two" so far.
fn dictating(
    cx: &mut TestAppContext,
) -> (
    FakeDaemon,
    Entity<MainWindow>,
    Entity<DictationStore>,
    Receiver<WorkerMsg>,
    &mut VisualTestContext,
) {
    let daemon = chats();
    daemon.returns::<methods::DraftsGet>(Draft::default());
    daemon.returns::<methods::DraftsSave>(Draft::default());
    let (_, view, vcx) = bench_on_a_chat(&daemon, cx);
    let _asked = daemon.hold::<methods::DictationStatus>();
    let composer = view.read_with(vcx, |v, cx| v.chat_pane.read(cx).composer.clone());
    composer.update_in(vcx, |c, window, cx| {
        c.set_text("Buy", window, cx);
        c.toggle_dictation(window, cx);
    });
    let dictation = composer.read_with(vcx, |c, _| c.dictation.clone().unwrap());
    let told = dictation.update(vcx, |d, _| d.listens_for_test());
    hears(&dictation, "two", false, vcx);
    assert_eq!(text(&view, vcx), "Buy two");
    (daemon, view, dictation, told, vcx)
}

fn text(view: &Entity<MainWindow>, vcx: &mut VisualTestContext) -> String {
    view.read_with(&vcx.cx, |v, cx| {
        v.chat_pane.read(cx).composer.read(cx).text(cx)
    })
}

fn saved(daemon: &FakeDaemon) -> String {
    let last = daemon.calls::<methods::DraftsSave>().pop().expect("a save");
    last["text"].as_str().unwrap().to_string()
}

/// The microphone goes off at once, and what was said comes into the draft, which a quit
/// leaves as it is.
#[gpui_kit::test]
fn a_closed_window_ends_its_dictation(cx: &mut TestAppContext) {
    for how in ways() {
        for (words, expected) in [("two lemons", "Buy two lemons"), ("", "Buy")] {
            let what = format!("{how:?}, {words:?}");
            let (daemon, view, dictation, told, vcx) = dictating(cx);
            close(how, vcx);
            assert!(stopped(&told), "{what}: it listens on");
            hears(&dictation, words, true, vcx);
            assert!(!dictation.read_with(&vcx.cx, |d, _| d.is_active()));
            assert_eq!(text(&view, vcx), expected, "{what}");
            vcx.cx.update(crate::desktop::store_on_quit);
            assert_eq!(saved(&daemon), expected, "{what}");
        }
    }
}

/// Hidden or minimized, or behind another app, it listens on.
#[gpui_kit::test]
fn a_hidden_window_dictates_on(cx: &mut TestAppContext) {
    let (_daemon, view, dictation, told, vcx) = dictating(cx);
    vcx.update(|window, _| window.activate_window());
    vcx.run_until_parked();
    vcx.deactivate_window();
    // What the pane does as the platform says that nothing of it shows.
    view.update(vcx, |v, cx| {
        v.chat_pane.update(cx, |p, cx| p.window_closing(cx))
    });
    vcx.run_until_parked();
    assert!(!stopped(&told));
    hears(&dictation, "two lemons", false, vcx);
    assert!(dictation.read_with(vcx, |d, _| d.is_listening()));
    assert_eq!(text(&view, vcx), "Buy two lemons");
}

/// The main window with note `n1` open, in front.
fn in_a_note(
    cx: &mut TestAppContext,
) -> (
    FakeDaemon,
    Entity<MainWindow>,
    Entity<NotePane>,
    &mut VisualTestContext,
) {
    let daemon = chats();
    daemon.on::<methods::NotesGet>(|_| {
        Ok(serde_json::json!({"note": detail("n1", "main", "Ridge at dawn")}))
    });
    daemon.on::<methods::NotesSave>(|_| {
        Ok(serde_json::to_value(detail("n1", "main", "kept")).unwrap())
    });
    let (stores, view, vcx) = bench_on_a_chat(&daemon, cx);
    stores.session.update(vcx, |s, cx| {
        let mut caps = s.system_capabilities.clone().unwrap_or_default();
        caps.notes = true;
        s.system_capabilities = Some(caps);
        cx.notify();
    });
    stores
        .navigation
        .update(vcx, |n, cx| n.open_item(AreaItem::Note("n1".into()), cx));
    vcx.update(|window, _| window.activate_window());
    redraw(vcx);
    let note = view.read_with(vcx, |v, cx| {
        let notes = v.area_pane.read(cx).notes.read(cx);
        notes.note.clone().expect("a note")
    });
    (daemon, view, note, vcx)
}

/// Another app in front changes nothing; then the window closes, and where it can be
/// opened again another view is in its place.
fn leave_and_close(
    how: Closes,
    told: &Receiver<WorkerMsg>,
    view: Entity<MainWindow>,
    vcx: &mut VisualTestContext,
) {
    vcx.deactivate_window();
    assert!(!stopped(told), "{how:?}: another app is in front");
    close(how, vcx);
    assert!(stopped(told), "{how:?}: it listens on");
    if !matches!(how, Closes::ToMenuBar) {
        vcx.cx
            .update(|cx| cx.global_mut::<AppState>().main_view = None);
        drop(view);
        vcx.cx.run_until_parked();
    }
}

/// A note's dictation ends as well, and its words are saved, also where another window
/// has taken the place of this one by then.
#[gpui_kit::test]
fn a_closed_window_ends_its_notes_dictation(cx: &mut TestAppContext) {
    for how in ways() {
        let (daemon, view, note, vcx) = in_a_note(cx);
        let _asked = daemon.hold::<methods::DictationStatus>();
        note.update_in(vcx, |n, window, cx| n.toggle_dictation(window, cx));
        let dictation = note.read_with(vcx, |n, _| n.dictation.clone());
        let told = dictation.update(vcx, |d, _| d.listens_for_test());
        drop(note);
        leave_and_close(how, &told, view, vcx);
        hears(&dictation, "Cairn on the left", true, vcx);
        let last = daemon.calls::<methods::NotesSave>().pop();
        let last = last.unwrap_or_else(|| panic!("{how:?}: not saved"));
        let ops = last["ops"].to_string();
        assert!(ops.contains("Cairn on the left"), "{how:?}: {ops}");
    }
}

/// So does Record Audio, and the note keeps the recording.
#[gpui_kit::test]
fn a_closed_window_ends_its_notes_recording(cx: &mut TestAppContext) {
    for how in ways() {
        let (daemon, view, note, vcx) = in_a_note(cx);
        let recorder = note.update(vcx, |n, cx| {
            n.record_input = Some(crate::voice::InputOverride::Denied);
            n.record_audio(cx);
            n.recorder.clone().unwrap()
        });
        let told = recorder.update(vcx, |r, _| r.records_for_test());
        let left = note.downgrade();
        drop(note);
        leave_and_close(how, &told, view, vcx);
        recorder.update(&mut vcx.cx, |_, cx| {
            cx.emit(RecorderEvent::Saved("/tmp/take.wav".into()))
        });
        vcx.cx.run_until_parked();
        let kept = daemon.calls::<methods::NotesAddRecording>();
        assert_eq!(kept.len(), 1, "{how:?}");
        assert_eq!(kept[0]["noteId"], "n1");
        assert_eq!(kept[0]["path"], "/tmp/take.wav");
        let stays = left.upgrade().is_some();
        assert_eq!(stays, matches!(how, Closes::ToMenuBar), "{how:?}");
    }
}

//! The Dock's Quit, a logout and a shutdown, as AppKit asks for them, and a note's last words.

use std::cell::Cell;
use std::time::Duration;

use gpui_kit::{TestAppContext, VisualTestContext};
use objc2_app_kit::NSApplicationTerminateReply as Reply;

use super::*;
use crate::shell::sheet::HeldAnswers;
use crate::shell::terminate::called;
use crate::stores::rpc::fake::FakeDaemon;
use crate::views::quitting::may_end;

fn saves(daemon: &FakeDaemon) {
    daemon.on::<methods::NotesSave>(|p| {
        let page = p["pageId"].as_str().unwrap_or("main").to_string();
        Ok(serde_json::to_value(bench::detail("n1", &page, "kept")).unwrap())
    });
}

fn types(pane: &Entity<NotePane>, words: &str, vcx: &mut VisualTestContext) {
    pane.update(vcx, |p, cx| {
        p.editor.update(cx, |e, cx| e.insert_text(words, cx))
    });
}

/// How many questions are up, each answered with `yes`.
fn answers(yes: bool, vcx: &mut VisualTestContext) -> usize {
    let asked = vcx.update(|_, cx| std::mem::take(&mut cx.default_global::<HeldAnswers>().0));
    let count = asked.len();
    for ask in asked {
        let _ = ask.send(yes);
    }
    vcx.run_until_parked();
    count
}

/// Words still in the pause before a save are saved before the app goes. With nothing to
/// save it goes at once.
#[gpui_kit::test]
fn a_notes_last_words_are_saved_before_the_mac_ends_the_app(cx: &mut TestAppContext) {
    let (daemon, _stores, area, vcx) = bench::open(cx);
    let pane = bench::pane(&area, vcx);
    saves(&daemon);
    let (ends, replies) = vcx.update(|_, cx| called(may_end, cx));
    assert_eq!(ends(), Reply::TerminateNow, "nothing to save");

    types(&pane, "Cairn ", vcx);
    let held = daemon.hold::<methods::NotesSave>();
    assert_eq!(ends(), Reply::TerminateLater);
    vcx.run_until_parked();
    assert_eq!(daemon.calls::<methods::NotesSave>().len(), 1);
    assert!(replies.borrow().is_empty(), "the save is on its way");
    held.release();
    vcx.run_until_parked();
    assert_eq!(replies.take(), [true]);
    assert_eq!(ends(), Reply::TerminateNow, "saved by now");
}

/// A background process that doesn't answer holds the end for as long as it does ⌘Q.
#[gpui_kit::test]
fn a_shutdown_never_hangs_on_a_save(cx: &mut TestAppContext) {
    let (daemon, _stores, area, vcx) = bench::open(cx);
    let pane = bench::pane(&area, vcx);
    let _held = daemon.hold::<methods::NotesSave>();
    types(&pane, "Cairn ", vcx);
    let (ends, replies) = vcx.update(|_, cx| called(may_end, cx));
    assert_eq!(ends(), Reply::TerminateLater);
    vcx.run_until_parked();
    vcx.executor().advance_clock(Duration::from_millis(2900));
    vcx.run_until_parked();
    assert!(replies.borrow().is_empty());
    vcx.executor().advance_clock(Duration::from_millis(200));
    vcx.run_until_parked();
    assert_eq!(replies.take(), [true]);
}

/// What can be saved is before the question about the rest, and what was typed while that
/// stood is after a yes. A Cancel changes nothing, and the next Quit does it all anew.
#[gpui_kit::test]
fn it_is_saved_before_the_question_and_after_it(cx: &mut TestAppContext) {
    let (daemon, _stores, area, vcx) = bench::open(cx);
    let pane = bench::pane(&area, vcx);
    saves(&daemon);
    let unsaved = Rc::new(Cell::new(true));
    vcx.update(|window, cx| {
        window.activate_window();
        cx.set_global(HeldAnswers::default());
        let holds = unsaved.clone();
        crate::stores::unsaved::asks_in("a test", move |_, _| holds.get(), |_, _| (), cx);
    });
    let (ends, replies) = vcx.update(|_, cx| called(may_end, cx));
    let saved = || {
        let calls = daemon.calls::<methods::NotesSave>();
        calls
            .last()
            .map(|call| call.to_string())
            .unwrap_or_default()
    };
    for (yes, before, meanwhile) in [(false, "Cairn ", "Dune "), (true, "Eddy ", "Firth ")] {
        types(&pane, before, vcx);
        let held = daemon.hold::<methods::NotesSave>();
        assert_eq!(ends(), Reply::TerminateLater);
        vcx.run_until_parked();
        assert_eq!(answers(yes, vcx), 0, "asked before it was saved");
        held.release();
        vcx.run_until_parked();
        assert!(saved().contains(before.trim()), "{}", saved());

        types(&pane, meanwhile, vcx);
        assert_eq!(answers(yes, vcx), 1);
        assert_eq!(replies.take(), [yes]);
        assert_eq!(saved().contains(meanwhile.trim()), yes, "{}", saved());
    }
}

/// What is typed elsewhere while the question stands is asked about as well, and nothing twice.
#[gpui_kit::test]
fn more_that_is_typed_meanwhile_is_asked_about(cx: &mut TestAppContext) {
    let (_daemon, _stores, _area, vcx) = bench::open(cx);
    let more = Rc::new(Cell::new(false));
    vcx.update(|window, cx| {
        window.activate_window();
        cx.set_global(HeldAnswers::default());
        let holds = more.clone();
        crate::stores::unsaved::asks_in("a test", |_, _| true, |_, _| (), cx);
        crate::stores::unsaved::asks_in("another", move |_, _| holds.get(), |_, _| (), cx);
    });
    let (ends, replies) = vcx.update(|_, cx| called(may_end, cx));
    for last in [false, true] {
        more.set(false);
        assert_eq!(ends(), Reply::TerminateLater);
        vcx.run_until_parked();
        more.set(true);
        assert_eq!(answers(true, vcx), 1);
        assert!(replies.borrow().is_empty(), "asked again");
        assert_eq!(answers(last, vcx), 1);
        assert_eq!(replies.take(), [last]);
        assert_eq!(answers(true, vcx), 0);
    }
}

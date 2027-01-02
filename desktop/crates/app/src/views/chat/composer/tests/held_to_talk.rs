//! Dictation held to talk.

use std::time::Duration;

use conduit_protocol::methods;
use gpui_kit::{point, px};

use super::*;
use crate::hold::{self, By};
use crate::stores::dictation::Phase;

/// The microphone's press and what its end leaves: a tap dictates until the next
/// press, letting go later is Stop, beside the button is Cancel, and a window that
/// is left is Stop without Auto-Send.
#[gpui_kit::test]
fn a_dictation_listens_while_it_is_held(cx: &mut TestAppContext) {
    let at = point(px(200.), px(300.));
    let beside = point(px(200.), px(400.));
    for (ms, up, goes_on) in [(100, at, true), (900, at, false), (900, beside, false)] {
        let daemon = FakeDaemon::new();
        // Still asked as it is let go.
        let _starting = daemon.hold::<methods::DictationStatus>();
        let (view, cx, _) = composer_on(daemon.clone(), cx);
        let dictation = cx.new(|_| DictationStore::new(daemon.rpc(), None));
        cx.update(|window, cx| {
            view.update(cx, |c, cx| {
                c.set_dictation(dictation.clone(), window, cx);
                c.press_to_dictate(By::Button(at), window, cx);
            })
        });
        cx.run_until_parked();
        assert!(dictation.read_with(cx, |d, _| d.is_active() && d.goes_through_pauses()));
        cx.executor().advance_clock(Duration::from_millis(ms));
        cx.run_until_parked();
        assert!(cx.update(|_, cx| hold::is_held(cx)));
        cx.update(|_, cx| hold::release_mouse(up, cx));
        cx.run_until_parked();
        let (active, held) =
            dictation.read_with(cx, |d, _| (d.is_active(), d.goes_through_pauses()));
        assert_eq!((active, held), (goes_on, false), "{ms} ms, up at {up:?}");

        if goes_on {
            // The next press ends it, and begins none.
            cx.update(|window, cx| {
                view.update(cx, |c, cx| c.press_to_dictate(By::Button(at), window, cx))
            });
            // Nor does a pause end it before.
            assert!(dictation.read_with(cx, |d, _| d.goes_through_pauses()));
            cx.update(|_, cx| hold::release_mouse(at, cx));
            cx.run_until_parked();
            assert!(!dictation.read_with(cx, |d, _| d.is_active()));
        }
    }
}

/// One that ends by itself, held still, leaves nothing to let go, and the next one
/// ends at a pause as ever.
#[gpui_kit::test]
fn a_dictation_over_while_it_is_held_leaves_the_next_as_it_is(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    let starting = daemon.hold::<methods::DictationStatus>();
    let (view, cx, _) = composer_on(daemon.clone(), cx);
    let dictation = cx.new(|_| DictationStore::new(daemon.rpc(), None));
    cx.update(|window, cx| {
        view.update(cx, |c, cx| {
            c.set_dictation(dictation.clone(), window, cx);
            c.press_to_dictate(By::Space, window, cx);
        })
    });
    cx.run_until_parked();
    // No daemon answers it: refused.
    starting.release();
    cx.run_until_parked();
    assert!(!dictation.read_with(cx, |d, _| d.is_active()));
    cx.executor().advance_clock(Duration::from_millis(200));
    cx.run_until_parked();
    assert!(!cx.update(|_, cx| hold::is_held(cx)));

    let _starting = daemon.hold::<methods::DictationStatus>();
    cx.update(|window, cx| view.update(cx, |c, cx| c.toggle_dictation(window, cx)));
    assert!(dictation.read_with(cx, |d, _| d.is_active() && !d.goes_through_pauses()));
}

/// Let go while what was said is being transcribed, as after the longest dictation, its
/// words are waited for. Let go before the microphone was open, it says that nothing was
/// heard, as a call does.
#[gpui_kit::test]
fn letting_go_early_or_late_loses_no_word(cx: &mut TestAppContext) {
    use conduit_protocol::CallHoldEnd::{Discard, Send};
    for (phase, end, taken, goes_on, says) in [
        (Phase::Transcribing, Send, false, true, false),
        (Phase::Transcribing, Discard, true, true, false),
        (Phase::Transcribing, Discard, false, false, false),
        (Phase::Starting, Send, false, false, true),
        (Phase::Starting, Discard, true, false, false),
    ] {
        let daemon = FakeDaemon::new();
        let rpc = daemon.rpc();
        let (view, cx, _) = composer_on(daemon.clone(), cx);
        let temp = crate::temp_dir_for_test();
        let scratch = temp.path().to_path_buf();
        let toasts = cx.update(|_, cx| {
            let stores = crate::stores::Stores::for_test(rpc.clone(), &scratch, cx);
            crate::install_state_for_test(stores.clone(), cx);
            stores.toasts
        });
        let dictation = cx.new(|_| DictationStore::new(rpc.clone(), None));
        dictation.update(cx, |d, _| d.phase = phase.clone());
        cx.update(|window, cx| {
            view.update(cx, |c, cx| {
                c.set_dictation(dictation.clone(), window, cx);
                c.let_go(end, true, taken, window, cx);
            })
        });
        cx.run_until_parked();
        let what = format!("{phase:?}, {end:?}, taken: {taken}");
        let active = dictation.read_with(cx, |d, _| d.is_active());
        assert_eq!(active, goes_on, "{what}");
        let said = toasts.read_with(cx, |t, _| !t.toasts.is_empty());
        assert_eq!(said, says, "{what}");
    }
}

/// Words that were in the box as the dictation was taken from the hand stay there,
/// though Auto-Send is on; the next dictation goes out, as the first one's end forgets
/// that.
#[gpui_kit::test]
fn a_dictation_taken_from_the_hand_does_not_send_itself(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    daemon.returns::<methods::ComposerOptions>(ComposerOptions {
        account_auto_send: Some(true),
        ..Default::default()
    });
    daemon.returns::<methods::SettingsInterface>(conduit_protocol::InterfaceSettingsDto {
        available: true,
        speech_auto_send: true,
        ..Default::default()
    });
    let rpc = daemon.rpc();
    let (view, cx, seen) = composer_on(daemon.clone(), cx);
    let temp = crate::temp_dir_for_test();
    let scratch = temp.path().to_path_buf();
    cx.update(|_, cx| {
        let stores = crate::stores::Stores::for_test(rpc.clone(), &scratch, cx);
        stores.interface.update(cx, |s, cx| s.refresh(cx));
        crate::install_state_for_test(stores, cx);
    });
    cx.run_until_parked();
    let dictation = cx.new(|_| DictationStore::new(rpc.clone(), None));
    cx.update(|window, cx| {
        view.update(cx, |c, cx| {
            c.set_dictation(dictation.clone(), window, cx);
        })
    });
    for (how, sent) in [("taken", 0), ("its window gone", 0), ("neither", 1)] {
        dictation.update(cx, |d, _| {
            d.phase = Phase::Listening {
                since: std::time::Instant::now(),
            }
        });
        view.update(cx, |c, cx| {
            c.dictation_base = Some(c.text(cx));
            match how {
                "taken" => c.dictation_taken = true,
                "its window gone" => c.window_gone(cx),
                _ => {}
            }
        });
        dictation.update(cx, |d, _| d.phase = Phase::Idle);
        for event in [
            DictationEvent::Text {
                text: "water the beans".into(),
                done: true,
            },
            DictationEvent::Ended { restore: false },
        ] {
            dictation.update(cx, |_, cx| cx.emit(event));
            cx.run_until_parked();
        }
        let submitted = (seen.borrow().iter())
            .filter(|e| matches!(e, ChatComposerEvent::Submit { .. }))
            .count();
        assert_eq!(submitted, sent, "{how}");
    }
}

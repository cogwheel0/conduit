use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};

use gpui_kit::TestAppContext;

use super::super::install_without_services;
use super::*;
use crate::shell::login_item::LoginItemStatus;

fn login(cx: &mut TestAppContext) -> LoginState {
    cx.update(|cx| shell(cx).unwrap().read(cx).login)
}

fn waits(cx: &mut TestAppContext) -> bool {
    cx.update(|cx| shell(cx).unwrap().read(cx).login_waits())
}

/// Until the first answer, the switch can't be used: it would be drawn off
/// for an app that opens at login.
#[gpui_kit::test]
fn the_app_goes_on_while_macos_is_asked_about_the_login_item(cx: &mut TestAppContext) {
    let asked = Arc::new(AtomicBool::new(false));
    cx.update(|cx| {
        install_without_services(cx);
        let asked = asked.clone();
        check_login_item(
            move || {
                asked.store(true, Ordering::SeqCst);
                LoginItemStatus::Enabled
            },
            cx,
        );
    });
    assert!(!asked.load(Ordering::SeqCst), "the start waits for macOS");
    assert_eq!(login(cx), LoginState::Unknown);
    assert!(waits(cx));
    cx.run_until_parked();
    assert_eq!(login(cx), LoginState::On);
    assert!(!waits(cx));
}

/// The switch stands where it was put, dimmed, until macOS has answered, and
/// two clicks end where the last one left it.
#[gpui_kit::test]
fn the_switch_does_not_wait_for_macos(cx: &mut TestAppContext) {
    use LoginItemStatus::{Enabled, NotRegistered};
    use std::sync::Mutex;
    let shown = |cx: &mut TestAppContext| {
        cx.update(|cx| {
            let shell = shell(cx).unwrap().read(cx);
            (shell.login_shown_on(), shell.login_waits())
        })
    };
    cx.update(install_without_services);
    for (clicks, refused, on) in [
        (&[true][..], false, true),
        (&[false], false, false),
        (&[true, false], false, false),
        (&[true, false, true], false, true),
        (&[false], true, true),
    ] {
        let asked = Arc::new(Mutex::new(vec![]));
        cx.update(|cx| {
            for click in clicks {
                let asked = asked.clone();
                let change = move |on: bool| {
                    asked.lock().unwrap().push(on);
                    match (refused, on) {
                        (true, _) => (Enabled, Some("not now".into())),
                        (_, true) => (Enabled, None),
                        (_, false) => (NotRegistered, None),
                    }
                };
                change_login_item(*click, change, cx);
                // What Settings asks as it opens waits for the change.
                check_login_item(|| LoginItemStatus::NotFound, cx);
            }
        });
        assert!(
            asked.lock().unwrap().is_empty(),
            "the click waits for macOS"
        );
        assert_eq!(shown(cx), (*clicks.last().unwrap(), true), "{clicks:?}");
        cx.run_until_parked();
        assert_eq!(shown(cx), (on, false), "{clicks:?}");
        assert_eq!(asked.lock().unwrap().last(), clicks.last());
        let error = cx.update(|cx| shell(cx).unwrap().read(cx).login_error.clone());
        assert_eq!(error.is_some(), refused);
    }
}

#[gpui_kit::test]
fn an_answer_from_before_a_later_question_is_dropped(cx: &mut TestAppContext) {
    cx.update(|cx| {
        install_without_services(cx);
        check_login_item(|| LoginItemStatus::Enabled, cx);
        check_login_item(|| LoginItemStatus::NotRegistered, cx);
    });
    cx.run_until_parked();
    assert_eq!(login(cx), LoginState::Off);
}

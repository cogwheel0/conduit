use std::cell::RefCell;

use gpui_kit::TestAppContext;

use super::*;
use crate::stores::rpc::fake::FakeDaemon;

/// A tab the window asked for by name that still waits to be taken over
/// is not activated again: the window would ask for ever.
#[test]
fn a_named_tab_still_waiting_is_unavailable_not_reselected() {
    assert_eq!(
        view_phase(ComputerViewState::Inactive, true),
        Phase::BrowserUnavailable
    );
    assert_eq!(
        view_phase(ComputerViewState::Inactive, false),
        Phase::Inactive
    );
    assert_eq!(view_phase(ComputerViewState::Empty, false), Phase::Empty);
}

/// Where WebKit can't hold the page to its rules, the window says that there is nothing
/// to see, also once the daemon's view comes, which it ends. Retry loads the page anew.
#[gpui_kit::test]
fn a_page_whose_rules_cannot_be_set_says_so_and_retry_loads_it_anew(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    daemon.returns::<methods::ComputerOpen>(ComputerView {
        surface: ComputerSurfaceKind::Desktop,
        state: ComputerViewState::Live,
        handle: Some("view".into()),
        stream_url: None,
        transport: "vnc".into(),
        audio: false,
        tab_id: None,
        title: String::new(),
        url: String::new(),
    });
    daemon.returns::<methods::ComputerClose>(conduit_protocol::OkResult { ok: true });
    let temp = crate::temp_dir_for_test();
    let stores = cx.update(|cx| {
        crate::views::test_globals(cx);
        Stores::for_test(daemon.rpc(), temp.path(), cx)
    });
    let asked: Rc<RefCell<Vec<oneshot::Sender<()>>>> = Rc::default();
    let (_says, notes) = mpsc::unbounded();
    let viewer = Viewer {
        webview: None,
        load: {
            let asked = asked.clone();
            Box::new(move |_| {
                let (tx, rx) = oneshot::channel();
                asked.borrow_mut().push(tx);
                Some(rx)
            })
        },
        notes,
    };
    let status = ComputerStatus {
        enabled: true,
        desktop: true,
        browser: false,
    };
    let chat = ComputerTarget::Chat("chat-tide".into());
    let answer = daemon.hold::<methods::ComputerOpen>();
    let (view, vcx) = cx.add_window_view(move |window, cx| {
        ComputerWindow::new(stores, chat, status, None, viewer, window, cx)
    });
    let phase = |vcx: &mut gpui_kit::VisualTestContext| view.read_with(vcx, |w, _| w.phase.clone());
    let refuse = || asked.borrow_mut().pop().unwrap().send(()).unwrap();

    // Before the daemon's answer.
    refuse();
    vcx.run_until_parked();
    assert_eq!(phase(vcx), Phase::Unavailable);
    assert!(daemon.calls::<methods::ComputerClose>().is_empty());
    answer.release();
    vcx.run_until_parked();
    assert_eq!(phase(vcx), Phase::Unavailable);
    assert_eq!(daemon.calls::<methods::ComputerClose>().len(), 1);

    // After it.
    view.update(vcx, |w, cx| w.open_surface(None, false, cx));
    vcx.run_until_parked();
    assert_eq!(phase(vcx), Phase::Connecting);
    refuse();
    vcx.run_until_parked();
    assert_eq!(phase(vcx), Phase::Unavailable);
    assert_eq!(daemon.calls::<methods::ComputerClose>().len(), 2);

    // Rules that are set: the page stays, whatever is opened in it.
    view.update(vcx, |w, cx| w.open_surface(None, false, cx));
    drop(asked.borrow_mut().pop().unwrap());
    vcx.run_until_parked();
    view.update(vcx, |w, cx| w.open_surface(None, false, cx));
    vcx.run_until_parked();
    assert_eq!(phase(vcx), Phase::Connecting);
    assert!(asked.borrow().is_empty());
}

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

/// The window's menus are heard with the keyboard nowhere in it, as it opens, and take it
/// from no field.
#[gpui_kit::test]
fn its_menus_are_heard_wherever_the_keyboard_is(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    daemon.returns::<methods::ComputerTabs>(Default::default());
    let temp = crate::temp_dir_for_test();
    let stores = cx.update(|cx| {
        crate::views::test_globals(cx);
        Stores::for_test(daemon.rpc(), temp.path(), cx)
    });
    let (_says, notes) = mpsc::unbounded();
    let viewer = Viewer {
        webview: None,
        load: Box::new(|_| None),
        notes,
    };
    let status = ComputerStatus {
        enabled: true,
        desktop: false,
        browser: true,
    };
    let chat = ComputerTarget::Chat("chat-tide".into());
    let (view, vcx) = cx.add_window_view(move |window, cx| {
        ComputerWindow::new(stores, chat, status, None, viewer, window, cx)
    });
    vcx.run_until_parked();
    for in_address in [false, true] {
        let address = view.read_with(vcx, |w, cx| w.address.focus_handle(cx));
        for button in ["computer-more-button", "computer-tabs-button"] {
            vcx.update(|window, cx| match in_address {
                true => window.focus(&address, cx),
                false => window.blur(cx),
            });
            vcx.run_until_parked();
            // Not by a click: a test's window has no title bar to press.
            let at = vcx.debug_bounds(button).expect(button).center();
            view.update_in(vcx, |w, window, cx| match button {
                "computer-more-button" => w.more_menu(at, window, cx),
                _ => w.tabs_menu(at, window, cx),
            });
            vcx.run_until_parked();
            let what = format!("{button}, in the address: {in_address}");
            // What AppKit answers with, once the menu it drew is picked from.
            if button == "computer-more-button" {
                let zoomed = view.read_with(vcx, |w, _| w.zoomed);
                vcx.dispatch_action(ComputerMore(MoreCommand::Zoom));
                let now = view.read_with(vcx, |w, _| w.zoomed);
                assert_ne!(now, zoomed, "{what}");
            } else {
                let asked = daemon.calls::<methods::ComputerTabs>().len();
                vcx.dispatch_action(ComputerTabsMenu::Refresh);
                vcx.run_until_parked();
                let now = daemon.calls::<methods::ComputerTabs>().len();
                assert_eq!(now, asked + 1, "{what}");
            }
            // Nor does a click beside it, on no button.
            let below = vcx.update(|window, _| window.viewport_size().height - px(8.));
            vcx.simulate_click(gpui_kit::point(px(8.), below), gpui_kit::Modifiers::none());
            let keeps = vcx.update(|window, _| address.is_focused(window));
            assert_eq!(keeps, in_address, "{what}");
        }
    }
}

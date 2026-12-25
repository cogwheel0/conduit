use conduit_protocol::{OkResult, TerminalAttached, TerminalPortsOpen, methods};
use gpui_kit::TestAppContext;

use super::TerminalPane;
use crate::stores::Stores;
use crate::stores::accounts::tests::{account, list};
use crate::stores::rpc::fake::FakeDaemon;

/// #1870: a handle whose detach is lost (the transport drops again) is
/// detached again at the next attach, so the daemon does not keep it,
/// and its Computer authority, until the account changes.
#[gpui_kit::test]
fn a_detach_that_failed_is_sent_again_at_the_next_attach(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    for handle in ["handle-first", "handle-second", "handle-third"] {
        daemon.once::<methods::TerminalAttach>(Ok(TerminalAttached {
            handle: handle.into(),
            cwd: "/".into(),
            supported: false,
            ports_open_in: TerminalPortsOpen::Preview,
        }));
    }
    daemon.once::<methods::TerminalDetach>(Err(conduit_daemon::protocol::error(
        conduit_daemon::protocol::codes::DISCONNECTED,
        "lost",
    )));
    daemon.returns::<methods::TerminalDetach>(OkResult { ok: true });
    let temp = crate::temp_dir_for_test();
    let scratch = temp.path().to_path_buf();
    let stores = cx.update(|cx| {
        crate::views::test_globals(cx);
        Stores::for_test(daemon.rpc(), &scratch, cx)
    });
    stores.accounts.update(cx, |a, cx| {
        a.adopt(list(vec![account("a", "Avery", true, true)]), cx)
    });
    let (pane, vcx) =
        cx.add_window_view(move |window, cx| TerminalPane::new(stores, "box".into(), window, cx));
    vcx.run_until_parked();

    pane.update(vcx, |p, cx| p.attach(cx));
    vcx.run_until_parked();
    pane.update(vcx, |p, cx| p.attach(cx));
    vcx.run_until_parked();
    let detached: Vec<_> = daemon
        .calls::<methods::TerminalDetach>()
        .iter()
        .map(|c| c["handle"].as_str().unwrap_or_default().to_string())
        .collect();
    assert_eq!(
        detached,
        ["handle-first", "handle-first", "handle-second"],
        "the lost detach was not sent again"
    );

    // Confirmed: not asked again.
    pane.update(vcx, |p, cx| p.release(cx));
    vcx.run_until_parked();
    assert_eq!(daemon.calls::<methods::TerminalDetach>().len(), 4);
}

/// A page whose terminal's session ended attaches again once by itself,
/// and each time somebody asks for its files; for another account than
/// its own, never.
#[gpui_kit::test]
fn a_page_of_an_ended_session_attaches_again(cx: &mut TestAppContext) {
    use crate::stores::accounts::tests::two;
    use crate::views::terminal::viewer::SESSION_ENDED;
    // How often the attach and then the list is told that the session
    // ended, and how many attaches follow by themselves and with Refresh or
    // Connect.
    let cases = [
        (0, 0, 1, 1),
        (0, 1, 2, 2),
        (1, 0, 2, 2),
        (0, 2, 2, 2),
        (0, 3, 2, 3),
        (2, 0, 2, 3),
    ];
    let ways = cases.into_iter().flat_map(|c| [(c, false), (c, true)]);
    for ((attaches, lists, by_itself, asked), connect) in ways {
        let what = format!("attach {attaches}, list {lists}, connect {connect}");
        let daemon = FakeDaemon::new();
        let ended = || conduit_daemon::protocol::error(SESSION_ENDED, "the account changed");
        for _ in 0..attaches {
            daemon.once::<methods::TerminalAttach>(Err(ended()));
        }
        for _ in 0..lists {
            daemon.once::<methods::TerminalList>(Err(ended()));
        }
        daemon.returns::<methods::TerminalDetach>(OkResult { ok: true });
        daemon.returns::<methods::TerminalAttach>(attached("1.h"));
        daemon.returns::<methods::TerminalList>(conduit_protocol::TerminalListing {
            path: "/".into(),
            entries: vec![conduit_protocol::TerminalEntry {
                name: "tides.txt".into(),
                path: "/tides.txt".into(),
                directory: false,
                size: None,
                modified_at_ms: None,
            }],
        });
        let (pane, stores, vcx) = pane_of(&daemon, two(), cx);
        let calls = || daemon.calls::<methods::TerminalAttach>().len();
        assert_eq!(calls(), by_itself, "{what}, by itself");
        pane.update(vcx, |p, cx| match connect {
            true => p.reconnect(cx),
            false => p.files.update(cx, |f, cx| f.refresh(cx)),
        });
        vcx.run_until_parked();
        assert_eq!(calls(), asked, "{what}, asked");
        let listed = pane.read_with(vcx, |p, cx| p.files.read(cx).entries().len());
        assert_eq!(listed, 1, "{what}");
        let said = stores.toasts.read_with(vcx, |t, _| t.toasts.len());
        assert_eq!(said, 0, "{what}");
    }
}

/// Every way a page attaches names its account, and the daemon refuses another
/// one's: the page then has no terminal, until the account news goes on.
#[gpui_kit::test]
fn a_page_attaches_for_its_own_account_only(cx: &mut TestAppContext) {
    use crate::stores::accounts::tests::{other, two};
    use crate::stores::connection::{ConnectionEvent, DaemonPhase};
    use crate::stores::session::tests::{handshake, request};
    use crate::views::terminal::viewer::SESSION_ENDED;
    use std::sync::{Arc, Mutex};
    #[derive(Clone, Copy, Debug)]
    enum Way {
        Connect,
        Refresh,
        Reconnected,
    }
    for way in [Way::Connect, Way::Refresh, Way::Reconnected] {
        // The account the daemon has in use.
        let active = Arc::new(Mutex::new("a"));
        let daemon = FakeDaemon::new();
        let now = active.clone();
        daemon.on::<methods::TerminalAttach>(move |asked| {
            if asked["accountId"] == *now.lock().unwrap() {
                Ok(serde_json::to_value(attached("1.h")).unwrap())
            } else {
                Err(conduit_daemon::protocol::error(SESSION_ENDED, "another"))
            }
        });
        daemon.returns::<methods::TerminalDetach>(OkResult { ok: true });
        daemon.returns::<methods::TerminalList>(conduit_protocol::TerminalListing {
            path: "/".into(),
            entries: vec![],
        });
        *active.lock().unwrap() = "b";
        let (pane, stores, vcx) = pane_of(&daemon, two(), cx);
        stores.connection.update(vcx, |c, _| {
            c.daemon = DaemonPhase::Running { pid: 7, port: 1 };
        });
        let handle = |vcx: &mut gpui_kit::VisualTestContext| {
            pane.read_with(vcx, |p, _| p.handle().map(str::to_string))
        };
        assert_eq!(handle(vcx), None, "{way:?}, opened");
        match way {
            Way::Connect => pane.update(vcx, |p, cx| p.reconnect(cx)),
            Way::Refresh => pane.update(vcx, |p, cx| p.files.update(cx, |f, cx| f.refresh(cx))),
            Way::Reconnected => stores.connection.update(vcx, |_, cx| {
                cx.emit(ConnectionEvent::Connected {
                    handshake: Box::new(handshake(Some(false))),
                    request: request(),
                })
            }),
        }
        vcx.run_until_parked();
        assert_eq!(handle(vcx), None, "{way:?}");
        let asked = daemon.calls::<methods::TerminalAttach>();
        assert!((3..=4).contains(&asked.len()), "{way:?}: {}", asked.len());
        assert!(asked.iter().all(|a| a["accountId"] == "a"), "{way:?}");

        // The daemon is with this account again, and the window hears of it.
        *active.lock().unwrap() = "a";
        for list in [other(), two()] {
            stores.accounts.update(vcx, |a, cx| a.adopt(list, cx));
        }
        vcx.run_until_parked();
        assert_eq!(handle(vcx).as_deref(), Some("1.h"), "{way:?}, back");
    }
}

/// A page opened before the window knows the account asks for nothing until
/// it does.
#[gpui_kit::test]
fn a_page_waits_for_its_account(cx: &mut TestAppContext) {
    use crate::stores::accounts::tests::two;
    let daemon = FakeDaemon::new();
    daemon.returns::<methods::TerminalAttach>(attached("1.h"));
    daemon.returns::<methods::TerminalList>(conduit_protocol::TerminalListing {
        path: "/".into(),
        entries: vec![],
    });
    let scratch = crate::temp_dir_kept_for_test();
    let stores = cx.update(|cx| {
        crate::views::test_globals(cx);
        Stores::for_test(daemon.rpc(), &scratch, cx)
    });
    let of = stores.clone();
    let (pane, vcx) =
        cx.add_window_view(move |window, cx| TerminalPane::new(of, "box".into(), window, cx));
    pane.update(vcx, |p, cx| p.reconnect(cx));
    vcx.run_until_parked();
    assert!(daemon.calls::<methods::TerminalAttach>().is_empty());
    stores.accounts.update(vcx, |a, cx| a.adopt(two(), cx));
    vcx.run_until_parked();
    let asked = daemon.calls::<methods::TerminalAttach>();
    assert_eq!(asked.len(), 1);
    assert_eq!(asked[0]["accountId"], "a");
}

/// The daemon is the same after the socket dropped, but the session of the
/// page's terminal ended meanwhile: it attaches again, once.
#[gpui_kit::test]
fn a_session_that_ended_while_the_socket_was_down_attaches_again(cx: &mut TestAppContext) {
    use crate::stores::accounts::tests::two;
    use crate::stores::connection::{ConnectionEvent, DaemonPhase};
    use crate::stores::session::tests::{handshake, request};
    let daemon = FakeDaemon::new();
    daemon.returns::<methods::TerminalDetach>(OkResult { ok: true });
    daemon.returns::<methods::TerminalAttach>(attached("0.h"));
    daemon.returns::<methods::TerminalList>(conduit_protocol::TerminalListing {
        path: "/".into(),
        entries: vec![],
    });
    let (pane, stores, vcx) = pane_of(&daemon, two(), cx);
    stores.connection.update(vcx, |c, _| {
        c.daemon = DaemonPhase::Running { pid: 7, port: 1 };
    });
    pane.update(vcx, |p, cx| p.attach(cx));
    vcx.run_until_parked();
    let calls = || {
        let attaches = daemon.calls::<methods::TerminalAttach>().len();
        (attaches, daemon.calls::<methods::TerminalDetach>().len())
    };
    let before = calls();

    let ended = conduit_daemon::protocol::error(
        crate::views::terminal::viewer::SESSION_ENDED,
        "the account changed",
    );
    daemon.once::<methods::TerminalList>(Err(ended));
    stores.connection.update(vcx, |_, cx| {
        cx.emit(ConnectionEvent::Connected {
            handshake: Box::new(handshake(Some(false))),
            request: request(),
        });
    });
    vcx.run_until_parked();
    assert_eq!(calls(), (before.0 + 1, before.1 + 1));
    let said = stores.toasts.read_with(vcx, |t, _| t.toasts.len());
    assert_eq!(said, 0);
}

/// A page released while it attaches leaves no handle in the daemon.
#[gpui_kit::test]
fn a_handle_that_comes_after_the_page_is_let_go(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    daemon.returns::<methods::TerminalAttach>(attached("late"));
    daemon.returns::<methods::TerminalDetach>(OkResult { ok: true });
    let slow = daemon.hold_one::<methods::TerminalAttach>(0);
    let accounts = list(vec![account("a", "Avery", true, true)]);
    let (pane, _, vcx) = pane_of(&daemon, accounts, cx);
    pane.update(vcx, |p, cx| p.release(cx));
    slow.release();
    vcx.run_until_parked();
    let let_go = daemon.calls::<methods::TerminalDetach>();
    assert_eq!(let_go, [serde_json::json!({"handle": "late"})]);
}

fn attached(handle: &str) -> TerminalAttached {
    TerminalAttached {
        handle: handle.into(),
        cwd: "/".into(),
        supported: false,
        ports_open_in: TerminalPortsOpen::Preview,
    }
}

fn pane_of<'a>(
    daemon: &FakeDaemon,
    accounts: conduit_protocol::AccountList,
    cx: &'a mut TestAppContext,
) -> (
    gpui_kit::Entity<TerminalPane>,
    Stores,
    &'a mut gpui_kit::VisualTestContext,
) {
    let scratch = crate::temp_dir_kept_for_test();
    let stores = cx.update(|cx| {
        crate::views::test_globals(cx);
        Stores::for_test(daemon.rpc(), &scratch, cx)
    });
    stores.accounts.update(cx, |a, cx| a.adopt(accounts, cx));
    let of = stores.clone();
    let (pane, vcx) =
        cx.add_window_view(move |window, cx| TerminalPane::new(of, "box".into(), window, cx));
    vcx.run_until_parked();
    (pane, stores, vcx)
}

/// The connection to the daemon and the shell's own socket are lost together,
/// and either is heard of first: the shell is connected again once. One that
/// ended by itself, was let go, or is lost later on, is not.
#[gpui_kit::test]
fn a_shell_lost_with_the_connection_comes_back_once(cx: &mut TestAppContext) {
    use crate::stores::accounts::tests::two;
    use crate::stores::connection::{ConnectionEvent, DaemonPhase};
    use crate::stores::session::tests::{handshake, request};
    use conduit_daemon::http::HttpClient;
    use conduit_daemon::terminal::TerminalEnd;
    #[derive(Clone, Copy, Debug, PartialEq)]
    enum Heard {
        Back,
        Shell(End),
        /// Disconnect is pressed.
        Left,
    }
    #[derive(Clone, Copy, Debug, PartialEq)]
    enum End {
        Lost,
        PingedOut,
        Exit,
        Refused,
        /// The daemon took the terminal back: another account is in use.
        TakenBack,
    }
    use {End::*, Heard::*};
    for (heard, connects) in [
        (vec![Shell(Lost), Back], 1),
        (vec![Back, Shell(Lost)], 1),
        (vec![Back, Shell(PingedOut)], 1),
        (vec![Back, Shell(Lost), Shell(Lost)], 1),
        (vec![Back, Shell(Exit)], 0),
        (vec![Back, Shell(TakenBack)], 0),
        (vec![Shell(Lost)], 0),
        (vec![Shell(Exit), Back], 0),
        (vec![Shell(Refused), Back], 1),
        // Let go, which counts, and not connected again.
        (vec![Left, Back], 1),
        // Connected again and let go: two, and no third.
        (vec![Shell(Lost), Back, Back, Left], 2),
    ] {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::TerminalAttach>(TerminalAttached {
            supported: true,
            ..attached("0.h")
        });
        daemon.returns::<methods::TerminalDetach>(OkResult { ok: true });
        daemon.returns::<methods::TerminalList>(conduit_protocol::TerminalListing {
            path: "/".into(),
            entries: vec![],
        });
        let (pane, stores, vcx) = pane_of(&daemon, two(), cx);
        stores.connection.update(vcx, |c, _| {
            c.daemon = DaemonPhase::Running { pid: 7, port: 1 };
            c.reached_at(HttpClient::new(1, "token"));
        });
        let console = pane.read_with(vcx, |p, _| p.console.clone());
        console.update(vcx, |c, _| c.opens_no_socket = true);
        pane.update(vcx, |p, cx| p.attach(cx));
        vcx.run_until_parked();
        console.update(vcx, |c, cx| c.link_opened(cx));
        let before = console.read_with(vcx, |c, _| c.connects());
        for event in &heard {
            match event {
                Back => stores.connection.update(vcx, |_, cx| {
                    cx.emit(ConnectionEvent::Connected {
                        handshake: Box::new(handshake(Some(false))),
                        request: request(),
                    })
                }),
                Left => pane.update(vcx, |p, cx| p.disconnect(cx)),
                Shell(end) => console.update(vcx, |c, cx| {
                    let end = match end {
                        Lost => TerminalEnd::Lost,
                        PingedOut => TerminalEnd::Closed(Some(1001)),
                        Exit => TerminalEnd::Closed(None),
                        Refused => TerminalEnd::Closed(Some(4502)),
                        TakenBack => TerminalEnd::Closed(Some(4404)),
                    };
                    c.link_opened(cx);
                    c.link_ended(end, cx)
                }),
            }
            vcx.run_until_parked();
        }
        let after = console.read_with(vcx, |c, _| c.connects());
        assert_eq!(after - before, connects, "{heard:?}");
    }
}

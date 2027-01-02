use conduit_daemon::terminal::{ShellAsk, TerminalEnd};
use conduit_protocol::{OkResult, TerminalAttached, TerminalPortsOpen, methods};
use gpui_kit::TestAppContext;

use super::{Mode, PortsRead, TerminalPane, ToolbarCommand};
use crate::l10n::ActiveL10n as _;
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
            lists_shells: false,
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
        stores.accounts.update(vcx, |a, cx| a.adopt(other(), cx));
        vcx.run_until_parked();
        let now = daemon.calls::<methods::TerminalAttach>().len();
        assert_eq!(now, asked.len(), "{way:?}: asked while another is in use");
        stores.accounts.update(vcx, |a, cx| a.adopt(two(), cx));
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

/// Ports that could not be read are not looked for any longer: the list says
/// so, and Try Again reads them, or attaches first where the terminal itself
/// is missing.
#[gpui_kit::test]
fn ports_that_could_not_be_read_say_so(cx: &mut TestAppContext) {
    use conduit_protocol::{TerminalPort, TerminalPorts};
    let refused = || {
        conduit_daemon::protocol::error(
            conduit_daemon::protocol::codes::DISCONNECTED,
            "unreachable",
        )
    };
    let ports = |numbers: &[u16]| TerminalPorts {
        ports: numbers
            .iter()
            .map(|&port| TerminalPort {
                port: port.into(),
                pid: None,
                process: None,
            })
            .collect(),
    };
    let daemon = FakeDaemon::new();
    daemon.returns::<methods::TerminalDetach>(OkResult { ok: true });
    daemon.once::<methods::TerminalAttach>(Err(refused()));
    daemon.returns::<methods::TerminalAttach>(attached("1.h"));
    let accounts = list(vec![account("a", "Avery", true, true)]);
    let (pane, _, vcx) = pane_of(&daemon, accounts, cx);
    let read = |vcx: &mut gpui_kit::VisualTestContext| {
        vcx.run_until_parked();
        let offered = vcx.debug_bounds("terminal-ports-retry").is_some();
        (pane.read_with(vcx, |p, _| p.ports_read()), offered)
    };
    pane.update(vcx, |p, cx| p.toggle_ports(cx));
    assert_eq!(read(vcx), (PortsRead::Failed, true), "no terminal");

    daemon.once::<methods::TerminalPorts>(Err(refused()));
    let button = vcx.debug_bounds("terminal-ports-retry").unwrap().center();
    vcx.simulate_click(button, gpui_kit::Modifiers::none());
    assert_eq!(read(vcx), (PortsRead::Failed, true), "attached");
    assert_eq!(daemon.calls::<methods::TerminalAttach>().len(), 2);

    let slow = daemon.hold_one::<methods::TerminalPorts>(0);
    daemon.once::<methods::TerminalPorts>(Ok(ports(&[3000])));
    let button = vcx.debug_bounds("terminal-ports-retry").unwrap().center();
    vcx.simulate_click(button, gpui_kit::Modifiers::none());
    assert_eq!(read(vcx), (PortsRead::Pending, false), "asked again");
    slow.release();
    assert_eq!(read(vcx), (PortsRead::Done, false));

    // The ports that are there stay when a later read fails.
    daemon.once::<methods::TerminalPorts>(Err(refused()));
    pane.update(vcx, |p, cx| p.load_ports(cx));
    assert_eq!(read(vcx), (PortsRead::Done, false));
    // An empty list may be out of date.
    for (answer, expected) in [
        (Ok(ports(&[])), PortsRead::Done),
        (Err(refused()), PortsRead::Failed),
    ] {
        daemon.once::<methods::TerminalPorts>(answer);
        pane.update(vcx, |p, cx| p.load_ports(cx));
        assert_eq!(read(vcx).0, expected);
    }
}

/// What the list of ports said before, that there are none or that they could
/// not be read, is not said while the terminal is attached again and they are
/// read anew.
#[gpui_kit::test]
fn no_ports_is_said_only_while_it_is_known(cx: &mut TestAppContext) {
    for failed_before in [false, true] {
        ports_while_attached_again(failed_before, cx);
    }
}

fn ports_while_attached_again(failed_before: bool, cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    daemon.returns::<methods::TerminalDetach>(OkResult { ok: true });
    daemon.once::<methods::TerminalAttach>(Ok(attached("1.h")));
    daemon.once::<methods::TerminalAttach>(Err(conduit_daemon::protocol::error(
        conduit_daemon::protocol::codes::DISCONNECTED,
        "unreachable",
    )));
    daemon.returns::<methods::TerminalAttach>(attached("2.h"));
    daemon.returns::<methods::TerminalPorts>(conduit_protocol::TerminalPorts { ports: vec![] });
    let accounts = list(vec![account("a", "Avery", true, true)]);
    let (pane, _, vcx) = pane_of(&daemon, accounts, cx);
    let read = |vcx: &mut gpui_kit::VisualTestContext| {
        vcx.run_until_parked();
        pane.read_with(vcx, |p, _| p.ports_read())
    };
    pane.update(vcx, |p, cx| p.toggle_ports(cx));
    assert_eq!(read(vcx), PortsRead::Done);
    if failed_before {
        daemon.once::<methods::TerminalPorts>(Err(conduit_daemon::protocol::error(
            "server.error",
            "refused",
        )));
        pane.update(vcx, |p, cx| p.load_ports(cx));
        assert_eq!(read(vcx), PortsRead::Failed);
    }
    pane.update(vcx, |p, cx| p.attach(cx));
    assert_eq!(read(vcx), PortsRead::Failed);

    let attaching = daemon.hold_one::<methods::TerminalAttach>(0);
    let reading = daemon.hold_one::<methods::TerminalPorts>(0);
    let button = vcx.debug_bounds("terminal-ports-retry").unwrap().center();
    vcx.simulate_click(button, gpui_kit::Modifiers::none());
    assert_eq!(read(vcx), PortsRead::Pending, "attaching");
    attaching.release();
    assert_eq!(read(vcx), PortsRead::Pending, "reading");
    reading.release();
    assert_eq!(read(vcx), PortsRead::Done);
}

/// A read of the ports that fails, or answers, after a newer one or after what
/// the daemon told of itself changes nothing.
#[gpui_kit::test]
fn a_late_read_of_the_ports_changes_nothing(cx: &mut TestAppContext) {
    use crate::stores::connection::ConnectionEvent;
    let port = |port| conduit_protocol::TerminalPort {
        port,
        pid: None,
        process: None,
    };
    for told in [true, false] {
        for fails in [true, false] {
            let daemon = FakeDaemon::new();
            daemon.returns::<methods::TerminalDetach>(OkResult { ok: true });
            daemon.returns::<methods::TerminalAttach>(attached("1.h"));
            daemon.returns::<methods::TerminalPorts>(conduit_protocol::TerminalPorts {
                ports: vec![],
            });
            let accounts = list(vec![account("a", "Avery", true, true)]);
            let (pane, stores, vcx) = pane_of(&daemon, accounts, cx);
            daemon.once::<methods::TerminalPorts>(if fails {
                Err(conduit_daemon::protocol::error("server.error", "refused"))
            } else {
                Ok(conduit_protocol::TerminalPorts {
                    ports: vec![port(8080)],
                })
            });
            let late = daemon.hold_one::<methods::TerminalPorts>(0);
            pane.update(vcx, |p, cx| p.toggle_ports(cx));
            vcx.run_until_parked();
            pane.read_with(vcx, |p, _| assert_eq!(p.ports_read(), PortsRead::Pending));
            if told {
                stores.connection.update(vcx, |_, cx| {
                    cx.emit(ConnectionEvent::Daemon(Box::new(
                        conduit_daemon::Event::TerminalChanged(conduit_protocol::TerminalChanged {
                            handle: "1.h".into(),
                            files: false,
                            ports: Some(vec![]),
                        }),
                    )))
                });
            } else {
                pane.update(vcx, |p, cx| p.load_ports(cx));
            }
            vcx.run_until_parked();
            late.release();
            vcx.run_until_parked();
            pane.read_with(vcx, |p, _| {
                assert_eq!(
                    p.ports_read(),
                    PortsRead::Done,
                    "told {told}, fails {fails}"
                );
                assert!(p.ports.is_empty(), "told {told}, fails {fails}");
            });
        }
    }
}

/// A handle the daemon no longer has is replaced when somebody asks again, for
/// the ports and for the files, but never by itself. A terminal's server that
/// finds nothing is asked again with the same one.
#[gpui_kit::test]
fn a_handle_that_is_gone_is_replaced_on_try_again(cx: &mut TestAppContext) {
    let missing = || conduit_daemon::protocol::error("resource.notFound", "no such handle");
    let not_there = || conduit_daemon::RpcError {
        args: [("status".to_string(), "404".to_string())].into(),
        ..missing()
    };
    let daemon = FakeDaemon::new();
    daemon.returns::<methods::TerminalDetach>(OkResult { ok: true });
    daemon.returns::<methods::TerminalAttach>(attached("1.h"));
    daemon.returns::<methods::TerminalPorts>(conduit_protocol::TerminalPorts { ports: vec![] });
    daemon.returns::<methods::TerminalList>(conduit_protocol::TerminalListing {
        path: "/".into(),
        entries: vec![],
    });
    let accounts = list(vec![account("a", "Avery", true, true)]);
    let (pane, _, vcx) = pane_of(&daemon, accounts, cx);
    pane.update(vcx, |p, cx| p.toggle_ports(cx));
    let attaches = |vcx: &mut gpui_kit::VisualTestContext| {
        vcx.run_until_parked();
        daemon.calls::<methods::TerminalAttach>().len()
    };
    assert_eq!(attaches(vcx), 1);

    daemon.once::<methods::TerminalPorts>(Err(missing()));
    pane.update(vcx, |p, cx| p.load_ports(cx));
    assert_eq!(attaches(vcx), 1, "by itself");
    // The next answers, and how many attaches there are after Try Again.
    for (answer, expected) in [(Some(missing()), 2), (Some(not_there()), 3), (None, 3)] {
        if let Some(refused) = answer {
            daemon.once::<methods::TerminalPorts>(Err(refused));
        }
        let button = vcx.debug_bounds("terminal-ports-retry").unwrap().center();
        vcx.simulate_click(button, gpui_kit::Modifiers::none());
        assert_eq!(attaches(vcx), expected);
    }
    assert_eq!(pane.read_with(vcx, |p, _| p.ports_read()), PortsRead::Done);

    let refresh = |vcx: &mut gpui_kit::VisualTestContext| {
        pane.update(vcx, |p, cx| p.files.update(cx, |f, cx| f.refresh(cx)));
        attaches(vcx)
    };
    daemon.once::<methods::TerminalList>(Err(missing()));
    assert_eq!(refresh(vcx), 3, "by itself");
    daemon.once::<methods::TerminalList>(Err(not_there()));
    assert_eq!(refresh(vcx), 4);
    assert_eq!(refresh(vcx), 4);
}

/// Attached again, the page stays in the folder it shows, and hears of its
/// changes.
#[gpui_kit::test]
fn a_terminal_attached_again_stays_in_its_folder(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    daemon.returns::<methods::TerminalDetach>(OkResult { ok: true });
    daemon.once::<methods::TerminalAttach>(Ok(attached("1.h")));
    daemon.returns::<methods::TerminalAttach>(attached("2.h"));
    daemon.returns::<methods::TerminalList>(conduit_protocol::TerminalListing {
        path: "/".into(),
        entries: vec![],
    });
    let accounts = list(vec![account("a", "Avery", true, true)]);
    let (pane, _, vcx) = pane_of(&daemon, accounts, cx);
    let files = pane.read_with(vcx, |p, _| p.files.clone());
    files.update(vcx, |f, cx| f.navigate("/app/notes".into(), cx));
    vcx.run_until_parked();
    let missing = conduit_daemon::protocol::error("resource.notFound", "no such handle");
    daemon.once::<methods::TerminalList>(Err(missing));
    for _ in 0..2 {
        files.update(vcx, |f, cx| f.refresh(cx));
        vcx.run_until_parked();
    }
    let place = serde_json::json!({"handle": "2.h", "path": "/app/notes/"});
    let listed = daemon.calls::<methods::TerminalList>();
    assert_eq!(listed.last(), Some(&place));
    assert_eq!(
        daemon.calls::<methods::TerminalWatch>().last(),
        Some(&place)
    );
}

/// That the files could not be read stays on the screen while a new folder is
/// being named, below its row.
#[gpui_kit::test]
fn a_folder_that_could_not_be_read_says_so_beside_a_new_one(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    daemon.returns::<methods::TerminalDetach>(OkResult { ok: true });
    daemon.returns::<methods::TerminalAttach>(attached("1.h"));
    daemon.once::<methods::TerminalList>(Err(conduit_daemon::protocol::error(
        "server.error",
        "refused",
    )));
    let accounts = list(vec![account("a", "Avery", true, true)]);
    let (pane, stores, vcx) = pane_of(&daemon, accounts, cx);
    pane.update_in(vcx, |p, window, cx| p.set_mode(Mode::Files, window, cx));
    vcx.run_until_parked();
    let before = vcx.debug_bounds("terminal-files-empty").unwrap();
    pane.update_in(vcx, |p, window, cx| {
        p.files.update(cx, |f, cx| f.start_new_folder(window, cx))
    });
    vcx.run_until_parked();
    let beside = vcx.debug_bounds("terminal-files-empty").unwrap();
    assert_eq!(f32::from(beside.top() - before.top()), 30.);
    assert_eq!(beside.bottom(), before.bottom());
    let said = stores.toasts.read_with(vcx, |t, _| t.toasts.len());
    assert_eq!(said, 0);
}

/// While another account is in use the ports can't be read, and asking again
/// would be refused: no Try Again. They are read once the account is back.
#[gpui_kit::test]
fn ports_of_another_account_offer_no_try_again(cx: &mut TestAppContext) {
    use crate::stores::accounts::tests::{other, two};
    use crate::views::terminal::viewer::SESSION_ENDED;
    let daemon = FakeDaemon::new();
    daemon.returns::<methods::TerminalDetach>(OkResult { ok: true });
    for _ in 0..2 {
        daemon.once::<methods::TerminalAttach>(Err(conduit_daemon::protocol::error(
            SESSION_ENDED,
            "the account changed",
        )));
    }
    daemon.returns::<methods::TerminalAttach>(attached("1.h"));
    daemon.returns::<methods::TerminalPorts>(conduit_protocol::TerminalPorts { ports: vec![] });
    let (pane, stores, vcx) = pane_of(&daemon, two(), cx);
    let read = |vcx: &mut gpui_kit::VisualTestContext| {
        vcx.run_until_parked();
        let offered = vcx.debug_bounds("terminal-ports-retry").is_some();
        (pane.read_with(vcx, |p, _| p.ports_read()), offered)
    };
    pane.update(vcx, |p, cx| p.toggle_ports(cx));
    assert_eq!(read(vcx), (PortsRead::Failed, false));
    stores.accounts.update(vcx, |a, cx| a.adopt(other(), cx));
    assert_eq!(read(vcx), (PortsRead::Failed, false));
    assert_eq!(daemon.calls::<methods::TerminalAttach>().len(), 2);
    stores.accounts.update(vcx, |a, cx| a.adopt(two(), cx));
    assert_eq!(read(vcx), (PortsRead::Done, false));
}

fn attached(handle: &str) -> TerminalAttached {
    TerminalAttached {
        handle: handle.into(),
        cwd: "/".into(),
        supported: false,
        lists_shells: false,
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

/// Shells lists what runs on the server; Open joins one on the page, End
/// Shell asks first, and Disconnect says that the shell goes on.
#[gpui_kit::test]
fn the_shells_of_a_page_are_listed_opened_and_ended(cx: &mut TestAppContext) {
    use crate::l10n::ActiveL10n as _;
    use crate::shell::sheet::HeldAnswers;
    use crate::stores::accounts::tests::{other, two};
    use crate::views::sheet;
    use crate::views::terminal::shells::{Listed, ShellsSheet, chat_of, opens};
    use conduit_protocol::{TerminalShellChat, TerminalShellDto, TerminalShells};
    let shell = |id: &str, shown| TerminalShellDto {
        id: id.into(),
        started_at_ms: None,
        program: None,
        shown,
        chat_id: None,
        chat_title: None,
        chat_kind: None,
    };
    let of = |id: &str, title: Option<&str>, kind| TerminalShellDto {
        chat_title: title.map(Into::into),
        chat_kind: Some(kind),
        ..shell(id, false)
    };
    let others = [
        // Its title comes from the server: not in disguise either.
        of("s-3", Some("Tide\u{202e} tables"), TerminalShellChat::Saved),
        of("s-4", None, TerminalShellChat::Deleted),
    ];
    let listed = |shells: Vec<TerminalShellDto>| TerminalShells {
        shells,
        only_begun_here: false,
    };
    let daemon = FakeDaemon::new();
    daemon.returns::<methods::TerminalAttach>(TerminalAttached {
        lists_shells: true,
        ..attached("0.h")
    });
    daemon
        .returns::<methods::TerminalShells>(listed(vec![shell("s-2", true), shell("s-1", false)]));
    daemon.returns::<methods::TerminalEndShell>(OkResult { ok: true });
    let (pane, stores, vcx) = pane_of(&daemon, two(), cx);
    let l10n = vcx.update(|_, cx| cx.l10n().clone());
    assert_eq!(chat_of(&shell("s-1", false), &l10n), None);
    assert_eq!(
        others.each_ref().map(|s| (chat_of(s, &l10n), opens(s))),
        [
            (Some("Tide_ tables".into()), true),
            (Some("Deleted Chat".into()), false)
        ]
    );
    let console = pane.read_with(vcx, |p, _| p.console.clone());
    console.update(vcx, |c, _| c.opens_no_socket = true);
    stores.connection.update(vcx, |c, _| {
        c.reached_at(conduit_daemon::http::HttpClient::new(1, "token"))
    });
    let open = |vcx: &mut gpui_kit::VisualTestContext| {
        vcx.update(|window, cx| {
            pane.update(cx, |p, cx| {
                p.run_toolbar(&ToolbarCommand::Shells, window, cx)
            })
        });
        vcx.run_until_parked();
        vcx.update(|_, cx| sheet::current::<ShellsSheet>(cx).expect("no sheet"))
    };

    let shells = open(vcx);
    shells.read_with(vcx, |s, _| {
        assert_eq!(
            s.listed,
            Listed::Shells(vec![shell("s-2", true), shell("s-1", false)])
        )
    });
    let named = |id: &str| serde_json::json!({"handle": "0.h", "shellId": id});

    // Ended only once it was asked, and the list is read again.
    for (answer, ended) in [(false, vec![]), (true, vec![named("s-1")])] {
        vcx.update(|_, cx| cx.set_global(HeldAnswers::default()));
        shells.update_in(vcx, |s, window, cx| s.end("s-1".into(), window, cx));
        vcx.run_until_parked();
        // A direct terminal's say that others' are not among them.
        daemon.returns::<methods::TerminalShells>(TerminalShells {
            only_begun_here: answer,
            ..listed(vec![shell("s-2", true)])
        });
        let asked = vcx.update(|_, cx| cx.default_global::<HeldAnswers>().0.remove(0));
        asked.send(answer).unwrap();
        vcx.run_until_parked();
        assert_eq!(daemon.calls::<methods::TerminalEndShell>(), ended);
        let direct = l10n.terminal_shells_note_direct();
        shells.read_with(vcx, |s, _| {
            assert_eq!(s.note(&l10n).starts_with(&direct), answer);
            assert!(s.note(&l10n).ends_with(&l10n.terminal_shells_note()));
        });
    }
    shells.read_with(vcx, |s, _| {
        assert_eq!(s.listed, Listed::Shells(vec![shell("s-2", true)]))
    });

    // Its row goes at the press, and is back with a word where that is refused.
    let refused = conduit_daemon::protocol::error("server.error", "no");
    daemon.once::<methods::TerminalEndShell>(Err(refused));
    let held = daemon.hold::<methods::TerminalEndShell>();
    vcx.update(|_, cx| cx.set_global(HeldAnswers::default()));
    shells.update_in(vcx, |s, window, cx| s.end("s-2".into(), window, cx));
    vcx.run_until_parked();
    let asked = vcx.update(|_, cx| cx.default_global::<HeldAnswers>().0.remove(0));
    asked.send(true).unwrap();
    vcx.run_until_parked();
    assert_eq!(shells.read_with(vcx, |s, _| s.shown()), Some(vec![]));
    let told =
        |vcx: &mut gpui_kit::VisualTestContext| stores.toasts.read_with(vcx, |t, _| t.toasts.len());
    assert_eq!(told(vcx), 0);
    held.release();
    vcx.run_until_parked();
    let back = Some(vec![shell("s-2", true)]);
    assert_eq!(shells.read_with(vcx, |s, _| s.shown()), back);
    assert_eq!(told(vcx), 1);

    // Refused with the list closed, and another one open by then, which left it out.
    let refused = conduit_daemon::protocol::error("server.error", "no");
    daemon.once::<methods::TerminalEndShell>(Err(refused));
    let held = daemon.hold::<methods::TerminalEndShell>();
    vcx.update(|_, cx| cx.set_global(HeldAnswers::default()));
    shells.update_in(vcx, |s, window, cx| s.end("s-2".into(), window, cx));
    vcx.run_until_parked();
    let asked = vcx.update(|_, cx| cx.default_global::<HeldAnswers>().0.remove(0));
    asked.send(true).unwrap();
    vcx.run_until_parked();
    vcx.update(|_, cx| sheet::dismiss(cx));
    vcx.run_until_parked();
    drop(shells);
    daemon.returns::<methods::TerminalShells>(listed(vec![]));
    let shells = open(vcx);
    assert_eq!(shells.read_with(vcx, |s, _| s.shown()), Some(vec![]));
    daemon.returns::<methods::TerminalShells>(listed(vec![shell("s-2", true)]));
    held.release();
    vcx.run_until_parked();
    let back = Some(vec![shell("s-2", true)]);
    assert_eq!(shells.read_with(vcx, |s, _| s.shown()), back);

    // Open shows the terminal and asks for that shell alone. One that can't be
    // shown brings the list back, which says so, and no other shell.
    pane.update_in(vcx, |p, window, cx| p.set_mode(Mode::Files, window, cx));
    shells.update(vcx, |s, cx| s.show("s-1".into(), cx));
    vcx.run_until_parked();
    assert!(vcx.update(|_, cx| sheet::current::<ShellsSheet>(cx).is_none()));
    assert_eq!(pane.read_with(vcx, |p, _| p.mode()), Mode::Console);
    let asked = |id: &str| Some(ShellAsk::Chosen(id.into()));
    assert_eq!(
        console.read_with(vcx, |c, _| c.ask().cloned()),
        asked("s-1")
    );
    let connects = console.read_with(vcx, |c, _| c.connects());
    console.update(vcx, |c, cx| {
        c.link_opened(cx);
        c.link_ended(TerminalEnd::Closed(Some(4502)), cx)
    });
    vcx.run_until_parked();
    let shells = vcx.update(|_, cx| sheet::current::<ShellsSheet>(cx).expect("no list"));
    assert!(shells.read_with(vcx, |s, _| s.failed));
    assert_eq!(console.read_with(vcx, |c, _| c.connects()), connects);

    shells.update(vcx, |s, cx| s.show("s-2".into(), cx));
    vcx.run_until_parked();
    assert_eq!(
        console.read_with(vcx, |c, _| c.ask().cloned()),
        asked("s-2")
    );
    console.update(vcx, |c, cx| {
        c.link_opened(cx);
        c.link_named("s-2", true, cx);
        c.link_ended(TerminalEnd::Closed(None), cx)
    });
    vcx.run_until_parked();
    assert!(vcx.update(|_, cx| sheet::current::<ShellsSheet>(cx).is_none()));
    // Connect goes back to it, if it still runs.
    pane.update(vcx, |p, cx| p.connect(cx));
    let last = Some(ShellAsk::Last("s-2".into()));
    assert_eq!(console.read_with(vcx, |c, _| c.ask().cloned()), last);

    // Asked in one account session, answered in another: nothing ends, and
    // the sheet goes.
    let shells = open(vcx);
    vcx.update(|_, cx| cx.set_global(HeldAnswers::default()));
    shells.update_in(vcx, |s, window, cx| s.end("s-2".into(), window, cx));
    vcx.run_until_parked();
    stores.accounts.update(vcx, |a, cx| a.adopt(other(), cx));
    let asked = vcx.update(|_, cx| cx.default_global::<HeldAnswers>().0.remove(0));
    let _ = asked.send(true);
    vcx.run_until_parked();
    assert_eq!(daemon.calls::<methods::TerminalEndShell>().len(), 3);
    assert!(vcx.update(|_, cx| sheet::current::<ShellsSheet>(cx).is_none()));

    // Disconnect: of the shell that was left, and not over another connection.
    // An older server lists one that ends as it is left.
    for (runs, keeps, again, says) in [
        (vec![shell("s-2", false)], true, false, true),
        (vec![shell("s-1", false)], true, false, false),
        (vec![], true, false, false),
        (vec![shell("s-2", false)], true, true, false),
        (vec![shell("s-2", false)], false, false, false),
    ] {
        daemon.returns::<methods::TerminalShells>(listed(runs));
        pane.update(vcx, |p, cx| p.attach(cx));
        vcx.run_until_parked();
        console.update(vcx, |c, cx| {
            c.link_opened(cx);
            c.link_named("s-2", keeps, cx);
            c.emulator().feed(b"\x1b[2J\x1b[3J\x1b[H");
        });
        let answer = daemon.hold_one::<methods::TerminalShells>(0);
        pane.update(vcx, |p, cx| p.disconnect(cx));
        vcx.run_until_parked();
        if again {
            pane.update(vcx, |p, cx| p.connect(cx));
            console.update(vcx, |c, cx| c.disconnect("left again", cx));
        }
        answer.release();
        vcx.run_until_parked();
        let said = pane.read_with(vcx, |p, cx| {
            let emulator = p.console.read(cx).emulator();
            emulator.select_all();
            emulator.selection_text().unwrap_or_default()
        });
        assert_eq!(said.contains("still running"), says, "{said}");
    }
}

/// An old server may list everyone's shells: none is asked for, and Disconnect says nothing of one.
#[gpui_kit::test]
fn a_page_that_cant_tell_its_shells_asks_for_none(cx: &mut TestAppContext) {
    use crate::stores::accounts::tests::two;
    use crate::views::terminal::shells::ShellsSheet;
    let daemon = FakeDaemon::new();
    daemon.returns::<methods::TerminalAttach>(attached("0.h"));
    let (pane, _, vcx) = pane_of(&daemon, two(), cx);
    vcx.update(|window, cx| {
        pane.update(cx, |p, cx| {
            p.run_toolbar(&ToolbarCommand::Shells, window, cx);
            p.disconnect(cx);
        })
    });
    vcx.run_until_parked();
    assert!(daemon.calls::<methods::TerminalShells>().is_empty());
    assert!(vcx.update(|_, cx| crate::views::sheet::current::<ShellsSheet>(cx).is_none()));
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
    #[derive(Clone, Copy, Debug, PartialEq)]
    enum Heard {
        Back,
        Opened,
        Said,
        /// What it said is known to its socket, and later to the window.
        Queued,
        Drawn,
        Shell(End),
        /// Disconnect is pressed.
        Left,
        /// The page attaches anew, which takes until all is heard.
        Attaches,
    }
    #[derive(Clone, Copy, Debug, PartialEq)]
    enum End {
        Lost,
        PingedOut,
        Exit,
        Refused,
        /// It never opened.
        TimedOut,
        /// The daemon took the terminal back: another account is in use.
        TakenBack,
    }
    use End::*;
    use Heard::{Attaches, Back, Drawn, Left, Opened, Said, Shell};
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
        (vec![Shell(TakenBack), Back], 0),
        // Let go, which counts, and not connected again.
        (vec![Left, Back], 1),
        // Connected again and let go: two, and no third.
        (vec![Shell(Lost), Back, Back, Left], 2),
        // It outlived the drop: what ends it later is another matter.
        (vec![Back, Said, Shell(Lost)], 0),
        // Said before the drop, drawn after it.
        (vec![Heard::Queued, Back, Drawn, Shell(Lost)], 1),
        (vec![Shell(Lost), Back, Back, Opened, Shell(Lost)], 1),
        // Still opening as the daemon is back, it is tried once more.
        (vec![Shell(Lost), Back, Back, Shell(TimedOut)], 2),
        (
            vec![Shell(Lost), Back, Back, Shell(TimedOut), Shell(TimedOut)],
            2,
        ),
        (vec![Shell(Lost), Back, Shell(TimedOut)], 1),
        // The shell of the attach, and none for the last one's.
        (vec![Back, Attaches, Shell(Lost)], 1),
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
        let attaches = daemon.calls::<methods::TerminalAttach>().len();
        let mut held = vec![];
        for event in &heard {
            match event {
                Opened => console.update(vcx, |c, cx| c.link_opened(cx)),
                Said => console.update(vcx, |c, cx| c.link_said(cx)),
                Heard::Queued => console.update(vcx, |c, _| c.link_heard()),
                Drawn => console.update(vcx, |c, cx| c.link_drawn(cx)),
                Attaches => {
                    held.push(daemon.hold_one::<methods::TerminalAttach>(0));
                    pane.update(vcx, |p, cx| p.attach(cx));
                }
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
                        TimedOut => TerminalEnd::Refused("timed out".into()),
                    };
                    c.link_ended(end, cx)
                }),
            }
            vcx.run_until_parked();
        }
        let asked = daemon.calls::<methods::TerminalAttach>().len() - attaches;
        assert_eq!(asked, held.len(), "{heard:?}: attaches");
        held.into_iter().for_each(|h| h.release());
        vcx.run_until_parked();
        let after = console.read_with(vcx, |c, _| c.connects());
        assert_eq!(after - before, connects, "{heard:?}");
    }
}

/// Back at the daemon that has the page's terminal, the page watches the
/// folder it shows again, as that may have been lost with the connection.
#[gpui_kit::test]
fn a_kept_page_watches_its_folder_again(cx: &mut TestAppContext) {
    use crate::stores::accounts::tests::two;
    use crate::stores::connection::{ConnectionEvent, DaemonPhase};
    use crate::stores::session::tests::{handshake, request};
    let daemon = FakeDaemon::new();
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
    pane.update(vcx, |p, cx| {
        p.files
            .update(cx, |f, cx| f.navigate("/srv/tides".into(), cx))
    });
    vcx.run_until_parked();
    let before = daemon.calls::<methods::TerminalWatch>().len();
    stores.connection.update(vcx, |_, cx| {
        cx.emit(ConnectionEvent::Connected {
            handshake: Box::new(handshake(Some(false))),
            request: request(),
        })
    });
    vcx.run_until_parked();
    assert_eq!(
        daemon.calls::<methods::TerminalWatch>()[before..],
        [serde_json::json!({"handle": "0.h", "path": "/srv/tides/"})]
    );
}

/// Files that the page reads again by itself and can't are told of only where
/// they are on the screen; those that somebody asks for, wherever they are by then.
#[gpui_kit::test]
fn files_not_read_again_are_told_of_where_they_show(cx: &mut TestAppContext) {
    use crate::stores::accounts::tests::two;
    use crate::stores::connection::{ConnectionEvent, DaemonPhase};
    use crate::stores::navigation::AreaItem;
    use crate::stores::session::tests::{handshake, request};
    #[derive(Clone, Copy, Debug, PartialEq)]
    enum Reads {
        Reconnected,
        Changed,
        Asked,
    }
    let daemon = FakeDaemon::new();
    daemon.returns::<methods::TerminalAttach>(attached("0.h"));
    daemon.on::<methods::TerminalList>(|_| {
        Ok(serde_json::json!({
            "path": "/", "entries": [{"name": "a", "path": "/a", "directory": false}]
        }))
    });
    let (pane, stores, vcx) = pane_of(&daemon, two(), cx);
    stores.connection.update(vcx, |c, _| {
        c.daemon = DaemonPhase::Running { pid: 7, port: 1 };
    });
    pane.update(vcx, |p, cx| p.attach(cx));
    vcx.run_until_parked();
    let event_of = |reads: Reads| match reads {
        Reads::Reconnected => Some(ConnectionEvent::Connected {
            handshake: Box::new(handshake(Some(false))),
            request: request(),
        }),
        Reads::Changed => {
            let changed = serde_json::json!({"handle": "0.h", "files": true});
            Some(ConnectionEvent::Daemon(Box::new(
                conduit_protocol::Event::TerminalChanged(serde_json::from_value(changed).unwrap()),
            )))
        }
        Reads::Asked => None,
    };
    let start = |reads: Reads, vcx: &mut gpui_kit::VisualTestContext| {
        match event_of(reads) {
            Some(event) => stores.connection.update(vcx, |_, cx| cx.emit(event)),
            None => pane.update(vcx, |p, cx| p.files.update(cx, |f, cx| f.refresh(cx))),
        }
        vcx.run_until_parked();
    };
    let said = |vcx: &mut gpui_kit::VisualTestContext| {
        vcx.update(|_, cx| {
            let text = cx.l10n().terminal_failed_to_load_files();
            stores.toasts.update(cx, |t, _| {
                let said = t.toasts.iter().filter(|t| t.message == text).count();
                t.toasts.clear();
                said
            })
        })
    };
    let refuse = || {
        let away = conduit_daemon::protocol::error("server.error", "away");
        daemon.once::<methods::TerminalList>(Err(away));
    };
    let here = Some(AreaItem::Terminal("box".into()));
    let other = Some(AreaItem::Terminal("shed".into()));
    for reads in [Reads::Reconnected, Reads::Changed, Reads::Asked] {
        for (shown, mode, on_screen) in [
            (here.clone(), Mode::Files, true),
            (here.clone(), Mode::Console, false),
            (other.clone(), Mode::Files, false),
            (None, Mode::Files, false),
        ] {
            stores.navigation.update(vcx, |n, cx| match shown.clone() {
                Some(item) => n.open_item(item, cx),
                None => n.new_chat(false, cx),
            });
            pane.update_in(vcx, |p, window, cx| p.set_mode(mode, window, cx));
            vcx.run_until_parked();
            let asked = daemon.calls::<methods::TerminalList>().len();
            refuse();
            start(reads, vcx);
            let what = format!("{reads:?}, {shown:?}, {mode:?}");
            assert_eq!(
                daemon.calls::<methods::TerminalList>().len(),
                asked + 1,
                "{what}"
            );
            let kept = pane.read_with(vcx, |p, cx| p.files.read(cx).entries().len());
            assert_eq!(kept, 1, "{what}: the files stay");
            assert_eq!(
                said(vcx),
                usize::from(on_screen || reads == Reads::Asked),
                "{what}"
            );
        }
    }

    // Somebody asks, a read of the page's own overtakes theirs, and they leave.
    for by in [Reads::Reconnected, Reads::Changed] {
        for fails in [true, false] {
            let what = format!("overtaken by {by:?}, which fails: {fails}");
            stores.navigation.update(vcx, |n, cx| {
                n.open_item(AreaItem::Terminal("box".into()), cx)
            });
            pane.update_in(vcx, |p, window, cx| p.set_mode(Mode::Files, window, cx));
            vcx.run_until_parked();
            let held = daemon.hold::<methods::TerminalList>();
            refuse();
            start(Reads::Asked, vcx);
            if fails {
                refuse();
            }
            start(by, vcx);
            stores.navigation.update(vcx, |n, cx| n.new_chat(false, cx));
            held.release();
            vcx.run_until_parked();
            assert_eq!(said(vcx), usize::from(fails), "{what}");
            // That answered them: the next one is the page's own again.
            refuse();
            start(by, vcx);
            assert_eq!(said(vcx), 0, "{what}, and then once more");
        }
    }
    // Another folder is another question.
    stores.navigation.update(vcx, |n, cx| {
        n.open_item(AreaItem::Terminal("box".into()), cx)
    });
    vcx.run_until_parked();
    let held = daemon.hold::<methods::TerminalList>();
    start(Reads::Asked, vcx);
    pane.update(vcx, |p, cx| {
        p.files.update(cx, |f, cx| f.navigate("/srv".into(), cx))
    });
    stores.navigation.update(vcx, |n, cx| n.new_chat(false, cx));
    held.release();
    vcx.run_until_parked();
    refuse();
    start(Reads::Changed, vcx);
    assert_eq!(said(vcx), 0, "in another folder");
}

/// A page that waits for its own account goes on once that is in use; one
/// whose attempt then failed is left to the user, whatever the accounts do.
#[gpui_kit::test]
fn a_failed_attempt_is_not_repeated_by_news_of_the_accounts(cx: &mut TestAppContext) {
    use crate::stores::accounts::tests::{other, two};
    use crate::views::terminal::viewer::SESSION_ENDED;
    let daemon = FakeDaemon::new();
    let refused = |code: &str| conduit_daemon::protocol::error(code, "refused");
    for code in [SESSION_ENDED, SESSION_ENDED, "server.unreachable"] {
        daemon.once::<methods::TerminalAttach>(Err(refused(code)));
    }
    daemon.returns::<methods::TerminalAttach>(attached("1.h"));
    let (pane, stores, vcx) = pane_of(&daemon, two(), cx);
    let asked = || daemon.calls::<methods::TerminalAttach>().len();
    assert_eq!(asked(), 2, "waits for its account");
    for attempts in [3, 3] {
        for list in [other(), two()] {
            stores.accounts.update(vcx, |a, cx| a.adopt(list, cx));
        }
        vcx.run_until_parked();
        assert_eq!(asked(), attempts);
    }
    pane.update(vcx, |p, cx| p.reconnect(cx));
    vcx.run_until_parked();
    assert_eq!(
        (asked(), pane.read_with(vcx, |p, _| p.handle().is_some())),
        (4, true)
    );
}

/// Esc in the search field closes it.
#[gpui_kit::test]
fn escape_closes_the_search_field(cx: &mut TestAppContext) {
    use crate::actions::StopGenerating;
    use gpui_kit::KeyBinding;
    let daemon = FakeDaemon::new();
    let scratch = crate::temp_dir_kept_for_test();
    let stopped = std::rc::Rc::new(std::cell::Cell::new(false));
    let stores = cx.update(|cx| {
        crate::views::test_globals(cx);
        // As the app has it: Esc is Stop Generating everywhere.
        cx.bind_keys([KeyBinding::new("escape", StopGenerating, None)]);
        let stopped = stopped.clone();
        cx.on_action(move |_: &StopGenerating, _| stopped.set(true));
        Stores::for_test(daemon.rpc(), &scratch, cx)
    });
    let (pane, vcx) =
        cx.add_window_view(move |window, cx| TerminalPane::new(stores, "box".into(), window, cx));
    vcx.run_until_parked();
    pane.update_in(vcx, |p, window, cx| p.open_find(window, cx));
    vcx.run_until_parked();
    vcx.update(|window, cx| window.draw(cx).clear(cx));
    // From the menu it stops the reply, and the field stays.
    vcx.dispatch_action(StopGenerating);
    assert!(stopped.replace(false));
    assert!(pane.read_with(vcx, |p, _| p.find_open()));
    vcx.simulate_keystrokes("escape");
    vcx.run_until_parked();
    assert!(!pane.read_with(vcx, |p, _| p.find_open()));
    assert!(!stopped.get());
}

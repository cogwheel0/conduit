use super::*;

#[test]
fn a_disguised_file_is_renamed_to_the_name_offered_when_submitted() {
    let entry = |name: &str, path: &str| TerminalEntry {
        name: name.into(),
        path: path.into(),
        directory: path.ends_with('/'),
        size: None,
        modified_at_ms: None,
    };
    let disguised = entry("report_gnp.exe", "/srv/report\u{202e}gnp.exe");
    assert!(renames(&disguised, "report_gnp.exe", true));
    assert!(!renames(&disguised, "report_gnp.exe", false));
    assert!(renames(&disguised, "a.exe", false));
    let plain = entry("notes", "/srv/notes/");
    assert!(!renames(&plain, "notes", true));
    // The field gives the name without its spaces: left as it was, it must
    // not go over the file that is called so.
    for spaced in [
        entry("notes.txt ", "/srv/notes.txt "),
        entry(" notes.txt", "/srv/ notes.txt"),
        entry("notes.txt ", "/srv/notes.txt /"),
    ] {
        assert!(!renames(&spaced, "notes.txt", true), "{}", spaced.path);
        assert!(!renames(&spaced, "notes.txt", false), "{}", spaced.path);
        assert!(renames(&spaced, "neap.txt", false), "{}", spaced.path);
    }
    assert_eq!(last_of("/srv/tides /"), "tides ");
    assert_eq!(last_of("/srv/notes/"), "notes");
}

#[test]
fn paths_split_into_crumbs_and_parents() {
    assert_eq!(as_dir("/home/demo"), "/home/demo/");
    assert_eq!(as_dir("/"), "/");
    assert_eq!(parent_of("/home/demo/"), "/home/");
    assert_eq!(parent_of("/home/demo/notes.txt"), "/home/demo/");
    assert_eq!(parent_of("/home/tides /low.txt"), "/home/tides /");
    assert_eq!(as_dir("/home/tides "), "/home/tides /");
    assert_eq!(parent_of("/home/"), "/");
    assert_eq!(parent_of("/"), "/");
    assert_eq!(
        crumbs("/home/demo/"),
        vec![
            ("/".to_string(), "/".to_string()),
            ("home".to_string(), "/home/".to_string()),
            ("demo".to_string(), "/home/demo/".to_string()),
        ]
    );
}

#[test]
fn names_must_name_one_entry() {
    assert!(valid_name("notes.txt"));
    assert!(valid_name(" spaced "));
    assert!(!valid_name(""));
    assert!(!valid_name("   "));
    assert!(!valid_name("a/b"));
    assert!(!valid_name(".."));
}

#[test]
fn sizes_read_as_finder_writes_them() {
    assert_eq!(human_size(12), "12 bytes");
    assert_eq!(human_size(1_500), "1.5 KB");
    assert_eq!(human_size(48_213), "48 KB");
    assert_eq!(human_size(3_200_000), "3.2 MB");
}

/// A download ends with the account session it began in: nothing is asked
/// and nothing said after a switch, and what a save panel open by then
/// answers isn't written.
#[gpui_kit::test]
fn a_download_ends_with_the_session_it_began_in(cx: &mut gpui_kit::TestAppContext) {
    use crate::stores::accounts::tests::{other, two};
    use crate::stores::rpc::fake::FakeDaemon;
    let daemon = FakeDaemon::new();
    daemon.on::<methods::TerminalDownload>(|_| {
        Ok(serde_json::json!({
            "name": "tides.txt", "contentType": "text/plain", "text": "High water"
        }))
    });
    daemon.returns::<methods::AccountsList>(two());
    let (stores, _, vcx) = crate::views::main_window::chat_menu_tests::bench(&daemon, cx);
    let temp = crate::temp_dir_for_test();
    #[derive(Clone, Copy, Debug, PartialEq)]
    enum Switch {
        Never,
        BeforeTheAnswer,
        BeforeARefusal,
        WithThePanelOpen,
        /// No switch: the socket dropped and is back, to the same daemon.
        ReconnectedWithThePanelOpen,
        RestartedWithThePanelOpen,
    }
    for switch in [
        Switch::Never,
        Switch::BeforeTheAnswer,
        Switch::BeforeARefusal,
        Switch::WithThePanelOpen,
        Switch::ReconnectedWithThePanelOpen,
        Switch::RestartedWithThePanelOpen,
    ] {
        // To the other account and back: the same id again.
        let away = |vcx: &mut gpui_kit::VisualTestContext| {
            for list in [other(), two()] {
                stores.accounts.update(vcx, |a, cx| a.adopt(list, cx));
            }
        };
        let connected = |pid: u32, vcx: &mut gpui_kit::VisualTestContext| {
            use crate::stores::connection::{ConnectionEvent, DaemonPhase};
            use crate::stores::session::tests::{handshake, request};
            stores.connection.update(vcx, |c, _| {
                c.daemon = DaemonPhase::Running { pid, port: 1 };
            });
            let event = ConnectionEvent::Connected {
                handshake: Box::new(handshake(Some(false))),
                request: request(),
            };
            vcx.update(|_, cx| stores.on_connection(&event, cx));
            vcx.run_until_parked();
        };
        connected(7, vcx);
        stores.accounts.update(vcx, |a, cx| a.adopt(two(), cx));
        let slow = daemon.hold_one::<methods::TerminalDownload>(0);
        if switch == Switch::BeforeARefusal {
            let error = conduit_daemon::protocol::error("server.error", "away");
            daemon.once::<methods::TerminalDownload>(Err(error));
        }
        vcx.update(|_, cx| {
            let began = InSession::now(&stores.accounts, cx);
            download(
                stores.clone(),
                "0.h1".into(),
                "/srv/tides.txt".into(),
                began,
                cx,
            );
        });
        vcx.run_until_parked();
        if matches!(switch, Switch::BeforeTheAnswer | Switch::BeforeARefusal) {
            away(vcx);
        }
        slow.release();
        vcx.run_until_parked();
        let asks = !matches!(switch, Switch::BeforeTheAnswer | Switch::BeforeARefusal);
        assert_eq!(vcx.did_prompt_for_new_path(), asks, "{switch:?}");
        let target = temp.path().join(format!("{switch:?}.txt"));
        if asks {
            match switch {
                Switch::WithThePanelOpen => away(vcx),
                Switch::ReconnectedWithThePanelOpen => connected(7, vcx),
                Switch::RestartedWithThePanelOpen => connected(8, vcx),
                _ => {}
            }
            let chosen = target.clone();
            vcx.simulate_new_path_selection(move |_| Some(chosen));
            vcx.run_until_parked();
        }
        let saved = matches!(switch, Switch::Never | Switch::ReconnectedWithThePanelOpen);
        assert_eq!(target.exists(), saved, "{switch:?}");
        let said = vcx.update(|_, cx| {
            let failed = cx.l10n().terminal_download_failed();
            let toasts = &stores.toasts.read(cx).toasts;
            toasts.iter().any(|t| failed == t.message)
        });
        assert!(!said, "{switch:?}");
    }
}

/// What the page has out ends quietly with the account session it began
/// in, by this window's word or the daemon's, and a change isn't followed
/// by a read. In a session that lasts, each says that it failed, once.
#[gpui_kit::test]
fn what_the_page_asked_for_ends_with_its_session(cx: &mut gpui_kit::TestAppContext) {
    use crate::stores::accounts::tests::{other, two};
    use crate::stores::rpc::fake::FakeDaemon;
    use crate::views::terminal::viewer::SESSION_ENDED;
    let daemon = FakeDaemon::new();
    let listing = || conduit_protocol::TerminalListing {
        path: "/srv/".into(),
        entries: vec![TerminalEntry {
            name: "a".into(),
            path: "/srv/a".into(),
            directory: false,
            size: None,
            modified_at_ms: None,
        }],
    };
    daemon.returns::<methods::TerminalList>(listing());
    let (stores, _, vcx) = crate::views::main_window::chat_menu_tests::bench(&daemon, cx);
    let files = vcx.update(|window, cx| {
        let stores = stores.clone();
        cx.new(|cx| FilesView::new(stores, window, cx))
    });
    #[derive(Clone, Copy, Debug, PartialEq)]
    enum Asked {
        List,
        Change(TerminalFileOp),
        Upload,
    }
    let changes = [
        TerminalFileOp::Mkdir,
        TerminalFileOp::Move,
        TerminalFileOp::Delete,
    ];
    let asked = [Asked::List, Asked::Upload]
        .into_iter()
        .chain(changes.map(Asked::Change));
    for asked in asked {
        // The daemon's error, whether this window knows of a switch, and
        // whether there are files on the screen.
        for (code, switched, shown) in [
            ("server.error", false, true),
            ("server.error", false, false),
            ("server.error", true, true),
            (SESSION_ENDED, false, true),
        ] {
            let what = format!("{asked:?}, {code}, switched {switched}, files {shown}");
            stores.accounts.update(vcx, |a, cx| a.adopt(two(), cx));
            files.update(vcx, |f, cx| f.open("0.h1".into(), "/srv".into(), cx));
            vcx.run_until_parked();
            if !shown {
                files.update(vcx, |f, _| {
                    f.entries.clear();
                    f.listed.clear()
                });
            }
            let began = vcx.update(|_, cx| InSession::now(&stores.accounts, cx));
            let error = conduit_daemon::protocol::error(code, "away");
            let refused = error.clone();
            let slow = match asked {
                Asked::List => {
                    daemon.once::<methods::TerminalList>(Err(error));
                    Some(daemon.hold_one::<methods::TerminalList>(0))
                }
                Asked::Change(_) => {
                    daemon.once::<methods::TerminalFileAction>(Err(error));
                    Some(daemon.hold_one::<methods::TerminalFileAction>(0))
                }
                Asked::Upload => None,
            };
            files.update(vcx, |f, cx| match asked {
                Asked::List => f.refresh(cx),
                Asked::Change(op) => f.file_action(op, "/srv/a".into(), None, "refused".into(), cx),
                Asked::Upload => f.busy = true,
            });
            vcx.run_until_parked();
            let lists = daemon.calls::<methods::TerminalList>().len();
            if switched {
                // Away and back: the same account is another session.
                for list in [other(), two()] {
                    stores.accounts.update(vcx, |a, cx| a.adopt(list, cx));
                }
            }
            match slow {
                Some(slow) => slow.release(),
                None => files.update(vcx, |f, cx| {
                    let failed = !over(&began, &refused, cx);
                    f.busy = false;
                    f.read_after(&began, failed.then(|| "refused".into()), cx)
                }),
            }
            vcx.run_until_parked();
            let said = vcx.update(|_, cx| {
                let list = cx.l10n().terminal_failed_to_load_files();
                stores.toasts.update(cx, |t, _| {
                    let said = t.toasts.iter();
                    let said = said.filter(|t| t.message == list || t.message == "refused");
                    let said = said.count();
                    t.toasts.clear();
                    said
                })
            });
            let lasts = code != SESSION_ENDED && !switched;
            // Without files the list says itself that it could not be read.
            let by_the_list = asked == Asked::List && !shown;
            assert_eq!(said, usize::from(lasts && !by_the_list), "{what}");
            if by_the_list {
                files.read_with(vcx, |f, _| assert!(f.says_failed(), "{what}"));
            }
            files.read_with(vcx, |f, _| assert!(!f.busy && !f.loading, "{what}"));
            if switched && asked != Asked::List {
                let now = daemon.calls::<methods::TerminalList>().len();
                assert_eq!(now, lists, "{what}: the folder was read again");
            }
        }
    }
}

/// What is chosen or confirmed is for the terminal and the folder it was asked
/// in. In another it does nothing, and says so.
#[gpui_kit::test]
fn an_answer_is_for_the_place_it_was_asked_in(cx: &mut gpui_kit::TestAppContext) {
    use crate::stores::accounts::tests::two;
    use crate::stores::rpc::fake::FakeDaemon;
    let daemon = FakeDaemon::new();
    daemon.returns::<methods::TerminalList>(conduit_protocol::TerminalListing {
        path: "/srv/".into(),
        entries: vec![TerminalEntry {
            name: "a.txt".into(),
            path: "/srv/a.txt".into(),
            directory: false,
            size: None,
            modified_at_ms: None,
        }],
    });
    daemon.returns::<methods::TerminalFileAction>(conduit_protocol::OkResult { ok: true });
    let (stores, _, vcx) = crate::views::main_window::chat_menu_tests::bench(&daemon, cx);
    stores.accounts.update(vcx, |a, cx| a.adopt(two(), cx));
    let temp = crate::temp_dir_for_test();
    let chosen = temp.path().join("tides.txt");
    std::fs::write(&chosen, b"High water").unwrap();
    // Nothing happens meanwhile, the terminal is attached again, or another
    // folder is opened.
    for (meanwhile, holds) in [(0, true), (1, false), (2, false)] {
        for deletes in [false, true] {
            let what = format!("meanwhile {meanwhile}, deletes {deletes}");
            let files = vcx.update(|window, cx| {
                cx.set_global(crate::shell::sheet::HeldAnswers::default());
                let stores = stores.clone();
                cx.new(|cx| FilesView::new(stores, window, cx))
            });
            files.update(vcx, |f, cx| f.open("0.h1".into(), "/srv".into(), cx));
            vcx.run_until_parked();
            let before = daemon.calls::<methods::TerminalFileAction>().len();
            files.update_in(vcx, |f, window, cx| match deletes {
                true => f.confirm_delete("/srv/a.txt", window, cx),
                false => f.pick_upload(window, cx),
            });
            vcx.run_until_parked();
            files.update(vcx, |f, cx| match meanwhile {
                0 => {}
                1 => f.open("0.h2".into(), "/home".into(), cx),
                _ => f.navigate("/srv/other".into(), cx),
            });
            vcx.run_until_parked();
            if deletes {
                let asked = vcx.update(|_, cx| {
                    let held = cx.default_global::<crate::shell::sheet::HeldAnswers>();
                    held.0.remove(0)
                });
                asked.send(true).unwrap();
            } else {
                let chosen = chosen.clone();
                vcx.simulate_path_prompt_response(move |_| Some(vec![chosen]));
            }
            vcx.run_until_parked();
            let deleted = daemon.calls::<methods::TerminalFileAction>().len() - before;
            assert_eq!(deleted, usize::from(deletes && holds), "{what}");
            let said = vcx.update(|_, cx| {
                let failed = match deletes {
                    true => cx.l10n().terminal_delete_failed(),
                    false => cx.l10n().terminal_upload_failed(),
                };
                stores.toasts.update(cx, |t, _| {
                    let said = t.toasts.iter().filter(|t| t.message == failed).count();
                    t.toasts.clear();
                    said
                })
            });
            assert_eq!(said, usize::from(!holds), "{what}");
        }
    }
}

/// The sheet that asks about a file is of one session: answered in
/// another, it deletes nothing there.
#[gpui_kit::test]
fn delete_is_answered_in_the_session_it_was_asked_in(cx: &mut gpui_kit::TestAppContext) {
    use crate::stores::accounts::tests::{other, two};
    use crate::stores::rpc::fake::FakeDaemon;
    let daemon = FakeDaemon::new();
    daemon.returns::<methods::TerminalList>(conduit_protocol::TerminalListing {
        path: "/srv/".into(),
        entries: vec![TerminalEntry {
            name: "a.txt".into(),
            path: "/srv/a.txt".into(),
            directory: false,
            size: None,
            modified_at_ms: None,
        }],
    });
    let (stores, _, vcx) = crate::views::main_window::chat_menu_tests::bench(&daemon, cx);
    let files = vcx.update(|window, cx| {
        let stores = stores.clone();
        cx.new(|cx| FilesView::new(stores, window, cx))
    });
    for switched in [false, true] {
        stores.accounts.update(vcx, |a, cx| a.adopt(two(), cx));
        files.update(vcx, |f, cx| f.open("0.h1".into(), "/srv".into(), cx));
        vcx.run_until_parked();
        let before = daemon.calls::<methods::TerminalFileAction>().len();
        vcx.update(|window, cx| {
            cx.set_global(crate::shell::sheet::HeldAnswers::default());
            files.update(cx, |f, cx| f.confirm_delete("/srv/a.txt", window, cx))
        });
        vcx.run_until_parked();
        if switched {
            stores.accounts.update(vcx, |a, cx| a.adopt(other(), cx));
            vcx.run_until_parked();
        }
        let asked = vcx.update(|_, cx| {
            let held = cx.default_global::<crate::shell::sheet::HeldAnswers>();
            held.0.remove(0)
        });
        assert_eq!(
            asked.is_canceled(),
            switched,
            "closed, switched: {switched}"
        );
        let _ = asked.send(true);
        vcx.run_until_parked();
        let deleted = daemon.calls::<methods::TerminalFileAction>().len() - before;
        assert_eq!(deleted, usize::from(!switched), "switched: {switched}");
    }
}

/// Esc in the name field leaves it, for Rename and New Folder: what was typed
/// is neither kept nor asked of the terminal.
#[gpui_kit::test]
fn escape_leaves_a_name_as_it_was(cx: &mut gpui_kit::TestAppContext) {
    use crate::stores::rpc::fake::FakeDaemon;
    use gpui_kit::KeyBinding;
    let daemon = FakeDaemon::new();
    daemon.returns::<methods::TerminalList>(conduit_protocol::TerminalListing {
        path: "/srv/".into(),
        entries: vec![TerminalEntry {
            name: "a".into(),
            path: "/srv/a".into(),
            directory: false,
            size: None,
            modified_at_ms: None,
        }],
    });
    let scratch = crate::temp_dir_kept_for_test();
    let stopped = Rc::new(std::cell::Cell::new(false));
    let stores = cx.update(|cx| {
        crate::views::test_globals(cx);
        // As the app has it: Esc is Stop Generating everywhere.
        cx.bind_keys([KeyBinding::new("escape", StopGenerating, None)]);
        let stopped = stopped.clone();
        cx.on_action(move |_: &StopGenerating, _| stopped.set(true));
        Stores::for_test(daemon.rpc(), &scratch, cx)
    });
    let (files, vcx) = cx.add_window_view(|window, cx| FilesView::new(stores, window, cx));
    files.update(vcx, |f, cx| f.open("0.h1".into(), "/srv".into(), cx));
    vcx.run_until_parked();
    for new_folder in [false, true] {
        files.update_in(vcx, |f, window, cx| match new_folder {
            true => f.start_new_folder(window, cx),
            false => f.start_rename("/srv/a", window, cx),
        });
        vcx.run_until_parked();
        vcx.update(|window, cx| window.draw(cx).clear(cx));
        vcx.simulate_input("b");
        // From the menu it stops the reply, and the field stays.
        stopped.set(false);
        vcx.dispatch_action(StopGenerating);
        assert!(stopped.replace(false), "new folder: {new_folder}");
        let typed = files.read_with(vcx, |f, cx| {
            let editing = f.editing.as_ref().expect("the field is open");
            editing.input.read(cx).value().to_string()
        });
        assert_eq!(typed, "b", "new folder: {new_folder}");
        vcx.simulate_keystrokes("escape");
        vcx.run_until_parked();
        files.read_with(vcx, |f, _| {
            assert!(f.editing.is_none(), "new folder: {new_folder}")
        });
        assert!(!stopped.get(), "new folder: {new_folder}");
    }
    assert!(daemon.calls::<methods::TerminalFileAction>().is_empty());
}

/// Ordering: a file is renamed, deleted or a folder made; the terminal answers late.
/// The folder shows it at once, over a list read meanwhile; refused, it is as it was.
/// What is made of a name on its way waits, and is not asked where that stayed.
#[gpui_kit::test]
fn a_change_shows_at_once_and_goes_back_where_it_is_refused(cx: &mut gpui_kit::TestAppContext) {
    use crate::stores::rpc::fake::FakeDaemon;
    use TerminalFileOp::{Delete, Mkdir, Move};
    let daemon = FakeDaemon::new();
    let entry = |name: &str, directory: bool| TerminalEntry {
        name: name.into(),
        path: format!("/srv/{name}{}", if directory { "/" } else { "" }),
        directory,
        size: None,
        modified_at_ms: None,
    };
    daemon.returns::<methods::TerminalList>(conduit_protocol::TerminalListing {
        path: "/srv/".into(),
        entries: vec![entry("docs", true), entry("a", false), entry("m", false)],
    });
    let (stores, _, vcx) = crate::views::main_window::chat_menu_tests::bench(&daemon, cx);
    let toasts = stores.toasts.clone();
    let files = vcx.update(|window, cx| cx.new(|cx| FilesView::new(stores, window, cx)));
    files.update(vcx, |f, cx| f.open("0.h1".into(), "/srv".into(), cx));
    vcx.run_until_parked();
    let shown = |vcx: &mut gpui_kit::VisualTestContext| {
        files.read_with(vcx, |f, _| {
            let names = f.entries.iter().map(|e| e.name.as_str());
            names.collect::<Vec<_>>().join(" ")
        })
    };
    let ask = |op, path: &str, to: Option<&str>, vcx: &mut gpui_kit::VisualTestContext| {
        let (path, to) = (format!("/srv/{path}"), to.map(|to| format!("/srv/{to}")));
        files.update(vcx, |f, cx| {
            f.file_action(op, path, to, "refused".into(), cx)
        });
        vcx.run_until_parked();
    };
    let calls = || daemon.calls::<methods::TerminalFileAction>().len();
    let refused = || Err(conduit_daemon::protocol::error("server.error", "no"));
    for (op, path, to, after) in [
        (Move, "a", Some("z"), "docs m z"),
        (Delete, "a", None, "docs m"),
        (Mkdir, "logs", None, "docs logs a m"),
    ] {
        daemon.once::<methods::TerminalFileAction>(refused());
        let held = daemon.hold_one::<methods::TerminalFileAction>(0);
        ask(op, path, to, vcx);
        assert_eq!(shown(vcx), after, "{op:?}");
        files.update(vcx, |f, cx| f.refresh(cx));
        vcx.run_until_parked();
        assert_eq!(shown(vcx), after, "{op:?}, over a list read meanwhile");
        held.release();
        vcx.run_until_parked();
        assert_eq!(shown(vcx), "docs a m", "{op:?}, refused");
    }

    // The name "a" is free only once the rename is made.
    let before = calls();
    daemon.once::<methods::TerminalFileAction>(refused());
    let held = daemon.hold_one::<methods::TerminalFileAction>(0);
    ask(Move, "a", Some("z"), vcx);
    ask(Move, "m", Some("a"), vcx);
    assert_eq!((shown(vcx).as_str(), calls() - before), ("docs a z", 1));
    let on_its_way = files.read_with(vcx, |f, _| f.entry("/srv/z").is_none());
    assert!(on_its_way, "a file still being renamed can be changed");
    held.release();
    vcx.run_until_parked();
    assert_eq!((shown(vcx).as_str(), calls() - before), ("docs a m", 1));

    // Attached again, the files are as listed, whatever the last terminal was asked; what
    // waited there is not asked any more, and did not fail.
    daemon.returns::<methods::TerminalFileAction>(conduit_protocol::OkResult { ok: true });
    toasts.update(vcx, |t, _| t.toasts.clear());
    let before = calls();
    let held = daemon.hold_one::<methods::TerminalFileAction>(0);
    ask(Move, "a", Some("z"), vcx);
    ask(Move, "m", Some("a"), vcx);
    files.update(vcx, |f, cx| {
        f.lost(cx);
        f.open("0.h2".into(), "/srv".into(), cx)
    });
    vcx.run_until_parked();
    assert_eq!((shown(vcx).as_str(), calls() - before), ("docs a m", 1));
    let reads = daemon.calls::<methods::TerminalList>().len();
    held.release();
    vcx.run_until_parked();
    assert_eq!((shown(vcx).as_str(), calls() - before), ("docs a m", 1));
    assert_eq!(daemon.calls::<methods::TerminalList>().len() - reads, 1);
    let told = toasts.read_with(vcx, |t, _| t.toasts.len());
    assert_eq!(told, 0, "what was not asked is said to fail");

    // Made, it stays so where the folder can't be read after it.
    daemon
        .once::<methods::TerminalList>(Err(conduit_daemon::protocol::error("server.error", "no")));
    ask(Delete, "a", None, vcx);
    assert_eq!(shown(vcx), "docs m");

    // So does a folder whose last file went.
    daemon.returns::<methods::TerminalList>(conduit_protocol::TerminalListing {
        path: "/srv/".into(),
        entries: vec![entry("a", false)],
    });
    files.update(vcx, |f, cx| f.refresh(cx));
    vcx.run_until_parked();
    daemon
        .once::<methods::TerminalList>(Err(conduit_daemon::protocol::error("server.error", "no")));
    ask(Delete, "a", None, vcx);
    files.read_with(vcx, |f, _| {
        assert!(f.failed && f.entries.is_empty());
        assert!(!f.says_failed(), "the emptied folder is said to be unread");
    });
}

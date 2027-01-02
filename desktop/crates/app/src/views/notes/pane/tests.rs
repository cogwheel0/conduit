//! NotePane's tests, moved out of `pane.rs` whole.

use super::*;

#[test]
fn addresses_without_a_scheme_become_web_or_mail_links() {
    assert_eq!(
        normalize_url("example.com/a".into()),
        "https://example.com/a"
    );
    assert_eq!(
        normalize_url("https://a.example".into()),
        "https://a.example"
    );
    assert_eq!(
        normalize_url("ada@example.com".into()),
        "mailto:ada@example.com"
    );
    assert_eq!(normalize_url("  ".into()), "");
}

#[test]
fn upload_types_follow_the_extension() {
    assert_eq!(mime_for("Recording.WAV"), Some("audio/wav"));
    assert_eq!(mime_for("notes.pdf"), Some("application/pdf"));
    assert_eq!(mime_for("archive"), None);
}

pub(crate) mod bench {
    use conduit_protocol::{NoteList, NoteRecordings, NoteResult, NoteSection, NoteSummary};
    use gpui_kit::{TestAppContext, VisualTestContext};

    use super::super::super::area::NotesArea;
    use super::*;
    use crate::stores::navigation::AreaItem;
    use crate::stores::rpc::fake::FakeDaemon;

    /// A recording of `page`, made under the account in charge.
    pub(super) fn take(pane: &NotePane, page: &str, cx: &gpui_kit::App) -> recordings::Recording {
        recordings::Recording {
            path: "/tmp/take.wav".into(),
            page: page.into(),
            account: pane.account_of_note(cx),
            refusals: 0,
        }
    }

    /// Page `page` of note `id`, its text `text`; the note has pages
    /// `main`, `p2` and `p3`.
    pub fn detail(id: &str, page: &str, text: &str) -> NoteDetail {
        NoteDetail {
            summary: NoteSummary {
                id: id.into(),
                title: "Trail log".into(),
                updated_at_ms: 1,
                pinned: false,
                preview: String::new(),
                conflict_copy: false,
                section: NoteSection::Today,
                can_edit: true,
                access_unverified: false,
                can_share: false,
                owner: None,
            },
            ops: vec![serde_json::json!({ "insert": format!("{text}\n") })],
            files: vec![],
            pages: ["main", "p2", "p3"]
                .iter()
                .map(|p| NotePageDto {
                    id: (*p).into(),
                    title: (*p).into(),
                    path: (*p).into(),
                    depth: 0,
                })
                .collect(),
            page_id: page.into(),
            markdown: text.into(),
            recovered_from: None,
            conflict_copy_id: None,
            conflict_copy_fill: None,
            conflict_fills: Some(5),
            unsent_draft: false,
        }
    }

    /// The text a page holds on the fake server.
    pub fn page_text(page: &str) -> &'static str {
        match page {
            "p2" => "Second page",
            "p3" => "Third page",
            _ => "Ridge at dawn",
        }
    }

    /// The notes area with note `n1` open.
    pub fn open(
        cx: &mut TestAppContext,
    ) -> (
        FakeDaemon,
        Stores,
        Entity<NotesArea>,
        &mut VisualTestContext,
    ) {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::NotesList>(NoteList { notes: vec![] });
        daemon.returns::<methods::NotesRecordings>(NoteRecordings {
            note_id: "n1".into(),
            recordings: vec![],
        });
        daemon.on::<methods::NotesGet>(|p| {
            let page = p["pageId"].as_str().unwrap_or("main");
            let id = p["id"].as_str().unwrap_or("n1");
            Ok(serde_json::to_value(NoteResult {
                note: Some(detail(id, page, page_text(page))),
            })
            .unwrap())
        });
        let stores = cx.update(|cx| {
            crate::views::test_globals(cx);
            let scratch = crate::temp_dir_kept_for_test();
            Stores::for_test(daemon.rpc(), &scratch, cx)
        });
        // Account `a` signed in.
        stores.accounts.update(cx, |a, cx| {
            use crate::stores::accounts::tests::{account, list};
            a.adopt(list(vec![account("a", "Avery", true, true)]), cx)
        });
        stores
            .navigation
            .update(cx, |n, cx| n.open_item(AreaItem::Note("n1".into()), cx));
        let s = stores.clone();
        let (area, vcx) = cx.add_window_view(move |window, cx| NotesArea::new(s, window, cx));
        vcx.run_until_parked();
        (daemon, stores, area, vcx)
    }

    pub fn pane(area: &Entity<NotesArea>, vcx: &mut VisualTestContext) -> Entity<NotePane> {
        area.read_with(vcx, |a, _| a.note_pane().cloned())
            .expect("a note shown")
    }

    pub fn text(pane: &Entity<NotePane>, vcx: &mut VisualTestContext) -> String {
        pane.read_with(vcx, |p, cx| p.editor.read(cx).doc.plain_text())
    }
}

/// A click into the title leaves the caret there; one beside the text goes on
/// into the text.
#[gpui_kit::test]
fn a_click_into_the_title_stays_there(cx: &mut gpui_kit::TestAppContext) {
    let (_daemon, _stores, area, vcx) = bench::open(cx);
    let pane = bench::pane(&area, vcx);
    vcx.run_until_parked();
    let title = vcx.debug_bounds("note-title").expect("the title is drawn");
    let click = |at, vcx: &mut gpui_kit::VisualTestContext| {
        vcx.simulate_click(at, gpui_kit::Modifiers::none());
        vcx.run_until_parked();
        pane.update_in(vcx, |p, window, cx| {
            p.title.read(cx).focus_handle(cx).is_focused(window)
        })
    };
    assert!(click(title.center(), vcx), "the text took the caret");
    let above = gpui_kit::point(title.left() + px(8.), title.top() - px(8.));
    assert!(!click(above, vcx));
}

/// The title wraps over several lines, but Return still goes on into the
/// note's text, and a line break never stays in the title (typed with
/// Shift or pasted).
#[gpui_kit::test]
fn return_in_the_title_moves_on_into_the_text(cx: &mut gpui_kit::TestAppContext) {
    let (_daemon, _stores, area, vcx) = bench::open(cx);
    let pane = bench::pane(&area, vcx);
    pane.update_in(vcx, |p, window, cx| {
        let focus = p.title.read(cx).focus_handle(cx);
        window.focus(&focus, cx);
        p.title
            .update(cx, |t, cx| t.set_value("Trail log", window, cx));
    });
    vcx.run_until_parked();
    vcx.simulate_keystrokes("enter");
    vcx.run_until_parked();
    let (title, in_text) = pane.read_with(vcx, |p, cx| {
        let focus = p.editor.read(cx).focus.clone();
        (p.title.read(cx).value().to_string(), focus)
    });
    let in_text = vcx.update(|window, _| in_text.is_focused(window));
    assert_eq!(title, "Trail log", "Return added nothing to the title");
    assert!(in_text, "Return moved on into the note's text");
    pane.update_in(vcx, |p, window, cx| {
        let focus = p.title.read(cx).focus_handle(cx);
        window.focus(&focus, cx);
    });
    vcx.run_until_parked();
    vcx.simulate_keystrokes("end shift-enter r");
    vcx.run_until_parked();
    assert_eq!(
        pane.read_with(vcx, |p, cx| p.title.read(cx).value().to_string()),
        "Trail log r",
        "a line break in the title becomes a space"
    );
}

/// A line break never reaches the title, and keeping it out is an edit
/// Undo knows: text pasted over the title comes back out with one Undo, and
/// Undo after Shift-Return steps back through what was typed before it.
#[gpui_kit::test]
fn a_title_keeps_its_undo_when_a_line_break_is_kept_out(cx: &mut gpui_kit::TestAppContext) {
    let m = if cfg!(target_os = "macos") {
        "cmd"
    } else {
        "ctrl"
    };
    let (_daemon, _stores, area, vcx) = bench::open(cx);
    let pane = bench::pane(&area, vcx);
    let title = |vcx: &mut gpui_kit::VisualTestContext| {
        pane.read_with(vcx, |p, cx| p.title.read(cx).value().to_string())
    };
    pane.update_in(vcx, |p, window, cx| {
        let focus = p.title.read(cx).focus_handle(cx);
        window.focus(&focus, cx);
        p.title.update(cx, |t, cx| t.set_value("", window, cx));
    });
    vcx.run_until_parked();
    vcx.simulate_input("Trail log");
    vcx.write_to_clipboard(gpui_kit::ClipboardItem::new_string("Ridge\nwalk".into()));
    vcx.simulate_keystrokes(&format!("{m}-a {m}-v"));
    vcx.run_until_parked();
    assert_eq!(title(vcx), "Ridge walk", "the pasted break became a space");
    vcx.simulate_keystrokes(&format!("{m}-z"));
    vcx.run_until_parked();
    assert_eq!(
        title(vcx),
        "Trail log",
        "one Undo brings the typed title back"
    );
    vcx.simulate_keystrokes("end shift-enter");
    vcx.run_until_parked();
    assert_eq!(title(vcx), "Trail log ");
    vcx.simulate_keystrokes(&format!("{m}-z"));
    vcx.run_until_parked();
    assert_eq!(title(vcx), "Trail log", "Undo takes back the space");
    vcx.simulate_keystrokes(&format!("{m}-z"));
    vcx.run_until_parked();
    assert_eq!(title(vcx), "", "and then the typing before it");
    // The caret stays where it was, however wide the characters before it.
    vcx.simulate_input("😀ab");
    vcx.simulate_keystrokes("home right shift-enter r");
    vcx.run_until_parked();
    assert_eq!(title(vcx), "😀 rab");
}

/// When the note stops being editable while its title has focus (another
/// user's share turned read-only), Shift-Return and a pasted line break
/// leave the title as it is, and the note is not left unsaved.
#[gpui_kit::test]
fn a_title_that_turns_read_only_takes_no_space_or_paste(cx: &mut gpui_kit::TestAppContext) {
    let m = if cfg!(target_os = "macos") {
        "cmd"
    } else {
        "ctrl"
    };
    let (daemon, _stores, area, vcx) = bench::open(cx);
    let pane = bench::pane(&area, vcx);
    pane.update_in(vcx, |p, window, cx| {
        let focus = p.title.read(cx).focus_handle(cx);
        window.focus(&focus, cx);
    });
    vcx.run_until_parked();
    daemon.on::<methods::NotesGet>(|p| {
        let page = p["pageId"].as_str().unwrap_or("main");
        let mut note = bench::detail("n1", page, bench::page_text(page));
        note.summary.can_edit = false;
        Ok(serde_json::to_value(conduit_protocol::NoteResult { note: Some(note) }).unwrap())
    });
    pane.update(vcx, |p, cx| p.changed_elsewhere(cx));
    vcx.run_until_parked();
    let state = |vcx: &mut gpui_kit::VisualTestContext| {
        pane.read_with(vcx, |p, cx| {
            (
                p.editable(),
                p.title.read(cx).value().to_string(),
                p.dirty(cx),
            )
        })
    };
    assert_eq!(state(vcx), (false, "Trail log".to_string(), false));
    vcx.simulate_keystrokes("end shift-enter");
    vcx.run_until_parked();
    assert_eq!(
        state(vcx),
        (false, "Trail log".to_string(), false),
        "Shift-Return"
    );
    vcx.write_to_clipboard(gpui_kit::ClipboardItem::new_string("Ridge\nwalk".into()));
    vcx.simulate_keystrokes(&format!("{m}-v"));
    vcx.run_until_parked();
    assert_eq!(
        state(vcx),
        (false, "Trail log".to_string(), false),
        "a pasted break"
    );
}

/// New Note answered after another account signed in: the note made
/// under the first account opens in nobody's window.
#[gpui_kit::test]
fn a_new_note_answered_after_a_switch_opens_nothing(cx: &mut gpui_kit::TestAppContext) {
    use crate::stores::accounts::tests::{account, list};
    use crate::stores::navigation::{AreaItem, Selection};
    let (daemon, stores, _area, vcx) = bench::open(cx);
    daemon.on::<methods::NotesSave>(|_| {
        Ok(serde_json::to_value(bench::detail("made-under-a", "main", "")).unwrap())
    });
    let late = daemon.hold::<methods::NotesSave>();
    vcx.update(|_, cx| super::super::new_note(&stores, cx));
    vcx.run_until_parked();
    stores.accounts.update(vcx, |a, cx| {
        a.adopt(
            list(vec![
                account("a", "Avery", false, true),
                account("b", "Blair", true, true),
            ]),
            cx,
        )
    });
    drop(late);
    vcx.run_until_parked();
    assert_ne!(
        stores
            .navigation
            .read_with(vcx, |n, _| n.selection().clone()),
        Selection::Area(AreaItem::Note("made-under-a".into())),
        "the last account's new note opened under the next"
    );
}

/// A note opened again while its save is still out shows the pane that
/// is saving it, not a fresh one reading the stored text from before
/// that save (whose own later save would write over it).
#[gpui_kit::test]
fn a_note_reopened_while_saving_shows_the_pane_saving_it(cx: &mut gpui_kit::TestAppContext) {
    use crate::stores::navigation::AreaItem;
    let (daemon, stores, area, vcx) = bench::open(cx);
    let pane = bench::pane(&area, vcx);
    daemon.on::<methods::NotesSave>(|p| {
        let page = p["pageId"].as_str().unwrap_or("main").to_string();
        Ok(serde_json::to_value(bench::detail("n1", &page, "kept")).unwrap())
    });
    let held = daemon.hold::<methods::NotesSave>();
    pane.update(vcx, |p, cx| {
        p.editor.update(cx, |e, cx| e.insert_text("Cairn ", cx))
    });
    stores
        .navigation
        .update(vcx, |n, cx| n.open_item(AreaItem::AllNotes, cx));
    vcx.run_until_parked();
    stores
        .navigation
        .update(vcx, |n, cx| n.open_item(AreaItem::Note("n1".into()), cx));
    vcx.run_until_parked();
    let shown = bench::pane(&area, vcx);
    assert_eq!(
        shown.entity_id(),
        pane.entity_id(),
        "a second pane opened over the save still out"
    );
    assert!(bench::text(&shown, vcx).contains("Cairn"));
    drop(held);
    vcx.run_until_parked();
}

/// A note left under one account while its save is out, then opened
/// under the next account (a note shared with both): a fresh pane, with
/// none of the last account's words; the last account gets its own pane
/// back once it is active again.
#[gpui_kit::test]
fn a_note_reopened_under_another_account_gets_its_own_pane(cx: &mut gpui_kit::TestAppContext) {
    use crate::stores::accounts::tests::{account, list};
    use crate::stores::navigation::AreaItem;
    let (daemon, stores, area, vcx) = bench::open(cx);
    let accounts = |active: &str| {
        list(vec![
            account("a", "Avery", active == "a", true),
            account("b", "Blair", active == "b", true),
        ])
    };
    stores
        .accounts
        .update(vcx, |a, cx| a.adopt(accounts("a"), cx));
    let pane = bench::pane(&area, vcx);
    daemon.on::<methods::NotesSave>(|p| {
        let page = p["pageId"].as_str().unwrap_or("main").to_string();
        Ok(serde_json::to_value(bench::detail("n1", &page, "kept")).unwrap())
    });
    let held = daemon.hold::<methods::NotesSave>();
    pane.update(vcx, |p, cx| {
        p.editor.update(cx, |e, cx| e.insert_text("Cairn ", cx))
    });
    stores
        .navigation
        .update(vcx, |n, cx| n.open_item(AreaItem::AllNotes, cx));
    vcx.run_until_parked();
    stores
        .accounts
        .update(vcx, |a, cx| a.adopt(accounts("b"), cx));
    vcx.run_until_parked();
    stores
        .navigation
        .update(vcx, |n, cx| n.open_item(AreaItem::Note("n1".into()), cx));
    vcx.run_until_parked();
    let shown = bench::pane(&area, vcx);
    assert_ne!(
        shown.entity_id(),
        pane.entity_id(),
        "the last account's pane was shown under the next account"
    );
    assert!(
        !bench::text(&shown, vcx).contains("Cairn"),
        "the last account's unsaved words showed under the next account"
    );
    drop(held);
    vcx.run_until_parked();
}

/// Another person has the account now, whose id stays: the open note and one left with
/// words not saved go, and nothing of them is sent to be saved any more.
#[gpui_kit::test]
fn notes_go_with_the_person_who_had_the_account(cx: &mut gpui_kit::TestAppContext) {
    use crate::stores::navigation::AreaItem;
    let (daemon, stores, area, vcx) = bench::open(cx);
    daemon.on::<methods::NotesSave>(|_| {
        let mut e = conduit_daemon::RpcError::new(conduit_protocol::ErrorCode::SessionExpired);
        e.args.insert("reason".into(), "account".into());
        Err(e)
    });
    for left in [true, false] {
        let pane = bench::pane(&area, vcx);
        pane.update(vcx, |p, cx| {
            p.editor.update(cx, |e, cx| e.insert_text("Cairn ", cx))
        });
        if left {
            stores
                .navigation
                .update(vcx, |n, cx| n.open_item(AreaItem::AllNotes, cx));
            vcx.run_until_parked();
        }
        let saves = daemon.calls::<methods::NotesSave>().len();
        vcx.update(|_, cx| crate::stores::chat_list::another_person(&stores, cx));
        vcx.run_until_parked();
        drop(pane);
        vcx.executor()
            .advance_clock(std::time::Duration::from_secs(120));
        vcx.run_until_parked();
        let now = daemon.calls::<methods::NotesSave>().len();
        assert_eq!(now, saves, "saved after they went, left: {left}");
        area.read_with(vcx, |a, _| assert!(a.note_pane().is_none()));
        stores
            .navigation
            .update(vcx, |n, cx| n.open_item(AreaItem::Note("n1".into()), cx));
        vcx.run_until_parked();
        let shown = bench::pane(&area, vcx);
        assert!(!bench::text(&shown, vcx).contains("Cairn"));
    }
}

/// The question about a draft that was refused, answered once another person has the
/// account: no note is made of it, and it isn't shown.
#[gpui_kit::test]
fn a_question_about_a_note_goes_with_the_person(cx: &mut gpui_kit::TestAppContext) {
    use crate::shell::sheet::HeldAnswers;
    use crate::stores::navigation::AreaItem;
    for keeps in [true, false] {
        let (daemon, stores, area, vcx) = bench::open(cx);
        vcx.update(|_, cx| cx.set_global(HeldAnswers::default()));
        daemon.on::<methods::NotesSave>(|p| {
            if p["id"].is_string() {
                let mut e = conduit_daemon::protocol::error("conflict", "read-only now");
                e.args.insert("reason".into(), "readOnly".into());
                return Err(e);
            }
            Ok(serde_json::to_value(bench::detail("n2", "main", "kept")).unwrap())
        });
        bench::pane(&area, vcx).update(vcx, |p, cx| {
            p.editor.update(cx, |e, cx| e.insert_text("Cairn ", cx))
        });
        stores
            .navigation
            .update(vcx, |n, cx| n.open_item(AreaItem::AllNotes, cx));
        vcx.run_until_parked();
        let mut asked = vcx.update(|_, cx| std::mem::take(&mut cx.global_mut::<HeldAnswers>().0));
        assert_eq!(asked.len(), 1);
        vcx.update(|_, cx| crate::stores::chat_list::another_person(&stores, cx));
        vcx.run_until_parked();
        asked.remove(0).send(keeps).unwrap();
        vcx.run_until_parked();
        let saves = daemon.calls::<methods::NotesSave>();
        assert!(saves.iter().all(|save| save["id"] == "n1"), "{saves:?}");
        area.read_with(vcx, |a, _| assert!(a.note_pane().is_none()));
        let shown = stores
            .navigation
            .read_with(vcx, |n, _| n.selected_item().cloned());
        assert_eq!(shown, None, "keeps: {keeps}");
    }
}

/// A link in a note opens as one in an answer Open WebUI holds: a chat, a
/// channel and a file of the account's server in the app, a path alone among
/// them, and any other in the browser.
#[gpui_kit::test]
fn a_notes_link_opens_as_any_link_the_server_holds(cx: &mut gpui_kit::TestAppContext) {
    let (daemon, stores, area, vcx) = bench::open(cx);
    vcx.update(|_, cx| crate::install_state_for_test(stores.clone(), cx));
    let pane = bench::pane(&area, vcx);
    daemon.returns::<methods::ChatsOpenShared>(
        serde_json::from_value(serde_json::json!({"outcome": "unknown"})).unwrap(),
    );
    daemon.returns::<methods::FilesResolveLink>(conduit_protocol::FileLinkTarget { file: None });
    daemon.returns::<methods::ChannelsResolveLink>(conduit_protocol::ChannelLinkTarget {
        channel_id: None,
        thread_id: None,
    });
    let mut click = |url: &str| {
        let editor = pane.read_with(vcx, |p, _| p.editor.clone());
        vcx.update(|_, cx| cx.open_url("about:none"));
        editor.update(vcx, |_, cx| cx.emit(EditorEvent::OpenLink(url.into())));
        vcx.run_until_parked();
        let asked = [
            daemon.calls::<methods::ChatsOpenShared>().len(),
            daemon.calls::<methods::ChannelsResolveLink>().len(),
            daemon.calls::<methods::FilesResolveLink>().len(),
        ];
        (asked, vcx.opened_url().unwrap())
    };
    let none = "about:none".to_string();
    assert_eq!(click("/c/chat-9").0, [1, 0, 0]);
    assert_eq!(click("/s/share-1").0, [2, 0, 0]);
    assert_eq!(click("https://garden.example/s/abc").0, [3, 0, 0]);
    assert_eq!(click("/channels/c1?thread=m7").0[1], 1);
    assert_eq!(click("/api/v1/files/f-42/content").0[2], 1);
    let web = "https://example.com/tides";
    assert_eq!(click(web).1, web);
    assert_eq!(click("mailto:ada@example.com").1, "mailto:ada@example.com");
    assert_eq!(click("file:///etc/hosts").1, none);
}

mod changed_elsewhere;
mod columns;
mod columns_edges;
mod columns_followups;
#[cfg(target_os = "macos")]
mod ends;
mod last_words;
mod list_tree;
mod model;
mod recording;
mod saving;
mod still;

/// A file's name need not say what it is: its stored type counts as well. A web
/// archive opens no app, but the sheet with its download.
#[gpui_kit::test]
fn a_notes_file_goes_by_its_type_too(cx: &mut gpui_kit::TestAppContext) {
    use crate::views::{sheet, terminal::viewer::FileSheet};
    let (_daemon, _stores, area, vcx) = bench::open(cx);
    let pane = bench::pane(&area, vcx);
    for action in [FileAction::Open, FileAction::QuickLook] {
        pane.update_in(vcx, |p, window, cx| {
            let (id, name) = ("f1".to_string(), "ferry".to_string());
            p.detail.as_mut().unwrap().files = vec![NoteFile {
                id: id.clone(),
                name: name.clone(),
                size: None,
                content_type: Some("application/x-webarchive".into()),
            }];
            p.file_action_for_tests(FileLink { id, name }, action, window, cx);
        });
        vcx.run_until_parked();
        vcx.update(|_, cx| {
            assert!(sheet::current::<FileSheet>(cx).is_some());
            sheet::dismiss(cx);
        });
        vcx.run_until_parked();
    }
}

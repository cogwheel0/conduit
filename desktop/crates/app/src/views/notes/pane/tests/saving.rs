//! NotePane's saving, draft and late-answer tests, moved whole.

use super::*;

/// A note change heard while the next page is read does not make the
/// page being left take typing again (its words would be replaced when
/// the next page shows).
#[gpui_kit::test]
fn a_change_heard_while_a_page_opens_takes_no_typing(cx: &mut gpui_kit::TestAppContext) {
    let (daemon, _stores, area, vcx) = bench::open(cx);
    let pane = bench::pane(&area, vcx);
    let held = daemon.hold_one::<methods::NotesGet>(0);
    pane.update_in(vcx, |p, window, cx| p.show_page("p2".into(), window, cx));
    vcx.run_until_parked();
    pane.update(vcx, |p, cx| p.changed_elsewhere(cx));
    vcx.run_until_parked();
    pane.update(vcx, |p, cx| {
        p.editor.update(cx, |e, cx| e.insert_text("Cairn ", cx))
    });
    assert!(
        !bench::text(&pane, vcx).contains("Cairn"),
        "a refresh made the page being left take typing"
    );
    held.release();
    vcx.run_until_parked();
    assert_eq!(bench::text(&pane, vcx), "Second page");
}

/// Quit after a save conduitd refused for another account, its account
/// active again by the answer: the save is tried again within Quit's
/// wait, not after the usual pause Quit would not wait out.
#[gpui_kit::test]
fn quit_waits_for_an_account_refusals_retry(cx: &mut gpui_kit::TestAppContext) {
    let (daemon, _stores, area, vcx) = bench::open(cx);
    let pane = bench::pane(&area, vcx);
    let mut refused = conduit_daemon::protocol::error("auth.sessionExpired", "another account");
    refused.args.insert("reason".into(), "account".into());
    daemon.once::<methods::NotesSave>(Err(refused));
    daemon.on::<methods::NotesSave>(|p| {
        let page = p["pageId"].as_str().unwrap_or("main").to_string();
        Ok(serde_json::to_value(bench::detail("n1", &page, "kept")).unwrap())
    });
    let quits = Rc::new(std::cell::Cell::new(0));
    pane.update(vcx, |p, cx| {
        p.editor.update(cx, |e, cx| e.insert_text("Cairn ", cx))
    });
    let q = quits.clone();
    vcx.update(|_, cx| crate::views::sheet::quit_with(cx, Rc::new(move |_| q.set(q.get() + 1))));
    vcx.run_until_parked();
    assert_eq!(daemon.calls::<methods::NotesSave>().len(), 1);
    assert_eq!(quits.get(), 0);
    vcx.executor().advance_clock(QUIT_RETRY_DELAY);
    vcx.run_until_parked();
    assert_eq!(
        daemon.calls::<methods::NotesSave>().len(),
        2,
        "the refused save waited longer than Quit does"
    );
    assert_eq!(quits.get(), 1);
}

/// Typing while another page is read goes nowhere: the page being left
/// takes no words until the next one shows, so nothing typed is
/// replaced by it.
#[gpui_kit::test]
fn typing_waits_for_the_page_being_opened(cx: &mut gpui_kit::TestAppContext) {
    let (daemon, _stores, area, vcx) = bench::open(cx);
    let pane = bench::pane(&area, vcx);
    let held = daemon.hold_one::<methods::NotesGet>(0);
    pane.update_in(vcx, |p, window, cx| p.show_page("p2".into(), window, cx));
    vcx.run_until_parked();
    pane.update(vcx, |p, cx| {
        p.editor.update(cx, |e, cx| e.insert_text("Cairn ", cx))
    });
    assert!(
        !bench::text(&pane, vcx).contains("Cairn"),
        "typing went into the page being left, to be replaced by the next"
    );
    held.release();
    vcx.run_until_parked();
    assert_eq!(bench::text(&pane, vcx), "Second page");
    assert!(
        !pane.read_with(vcx, |p, cx| p.editor.read(cx).is_read_only()),
        "the page shown takes no typing"
    );
}

/// Quit after a failed save waits for the save tried again, within
/// Quit's wait: the note's text is not left unsaved.
#[gpui_kit::test]
fn quit_waits_for_a_failed_saves_retry(cx: &mut gpui_kit::TestAppContext) {
    let (daemon, _stores, area, vcx) = bench::open(cx);
    let pane = bench::pane(&area, vcx);
    daemon.once::<methods::NotesSave>(Err(conduit_daemon::protocol::error(
        "rpc.daemonUnavailable",
        "away",
    )));
    daemon.on::<methods::NotesSave>(|p| {
        let page = p["pageId"].as_str().unwrap_or("main").to_string();
        Ok(serde_json::to_value(bench::detail("n1", &page, "kept")).unwrap())
    });
    let quits = Rc::new(std::cell::Cell::new(0));
    pane.update(vcx, |p, cx| {
        p.editor.update(cx, |e, cx| e.insert_text("Cairn ", cx))
    });
    let q = quits.clone();
    vcx.update(|_, cx| crate::views::sheet::quit_with(cx, Rc::new(move |_| q.set(q.get() + 1))));
    vcx.run_until_parked();
    assert_eq!(daemon.calls::<methods::NotesSave>().len(), 1);
    assert_eq!(
        quits.get(),
        0,
        "the app quit after a failed save, the note's text unsaved"
    );
    vcx.executor().advance_clock(QUIT_RETRY_DELAY);
    vcx.run_until_parked();
    assert_eq!(daemon.calls::<methods::NotesSave>().len(), 2);
    assert_eq!(quits.get(), 1);
}

/// A transcript that comes in after the page changed is not put into
/// the page shown then.
#[gpui_kit::test]
fn a_transcript_after_a_page_change_goes_nowhere(cx: &mut gpui_kit::TestAppContext) {
    let (_daemon, _stores, area, vcx) = bench::open(cx);
    let pane = bench::pane(&area, vcx);
    let asked = pane.read_with(vcx, |p, _| Transcription {
        block: None,
        page: p.page_asked,
    });
    pane.update_in(vcx, |p, window, cx| p.show_page("p2".into(), window, cx));
    vcx.run_until_parked();
    assert_eq!(bench::text(&pane, vcx), "Second page");
    pane.update(vcx, |p, cx| {
        p.transcribed(asked, Ok("Heard by the river".into()), cx)
    });
    assert_eq!(
        bench::text(&pane, vcx),
        "Second page",
        "the first page's transcript went into the second"
    );
}

/// A note left while its save fails is kept, and saved again, until
/// its text is kept: the departing pane is not let go with it.
#[gpui_kit::test]
fn a_note_left_is_saved_again_after_a_failed_save(cx: &mut gpui_kit::TestAppContext) {
    use crate::stores::navigation::AreaItem;
    let (daemon, stores, area, vcx) = bench::open(cx);
    let pane = bench::pane(&area, vcx);
    daemon.once::<methods::NotesSave>(Err(conduit_daemon::protocol::error(
        "rpc.daemonUnavailable",
        "away",
    )));
    daemon.on::<methods::NotesSave>(|p| {
        let page = p["pageId"].as_str().unwrap_or("main").to_string();
        Ok(serde_json::to_value(bench::detail("n1", &page, "kept")).unwrap())
    });
    pane.update(vcx, |p, cx| {
        p.editor.update(cx, |e, cx| e.insert_text("Cairn ", cx))
    });
    // Only the area holds the pane from here.
    drop(pane);
    stores
        .navigation
        .update(vcx, |n, cx| n.open_item(AreaItem::AllNotes, cx));
    vcx.run_until_parked();
    assert_eq!(daemon.calls::<methods::NotesSave>().len(), 1);
    vcx.executor().advance_clock(RETRY_DELAY);
    vcx.run_until_parked();
    assert_eq!(
        daemon.calls::<methods::NotesSave>().len(),
        2,
        "the note left was dropped with its unsaved text"
    );
}

/// A save refused (the note read-only now) after the note was left: the
/// draft's choices are offered then, and keeping it saves it as a note of
/// its own.
#[gpui_kit::test]
fn a_draft_refused_after_leaving_is_offered_back(cx: &mut gpui_kit::TestAppContext) {
    use crate::stores::navigation::AreaItem;
    let (daemon, stores, area, vcx) = bench::open(cx);
    vcx.update(|_, cx| cx.set_global(crate::shell::sheet::AutoAnswer(Some(true))));
    daemon.on::<methods::NotesSave>(|p| {
        if p["id"].is_string() {
            let mut e = conduit_daemon::protocol::error("conflict", "read-only now");
            e.args.insert("reason".into(), "readOnly".into());
            return Err(e);
        }
        Ok(serde_json::to_value(bench::detail("n2", "main", "kept")).unwrap())
    });
    let pane = bench::pane(&area, vcx);
    let late = daemon.hold::<methods::NotesSave>();
    pane.update(vcx, |p, cx| {
        p.editor.update(cx, |e, cx| e.insert_text("Cairn ", cx))
    });
    drop(pane);
    stores
        .navigation
        .update(vcx, |n, cx| n.open_item(AreaItem::AllNotes, cx));
    vcx.run_until_parked();
    drop(late);
    vcx.run_until_parked();
    let saves = daemon.calls::<methods::NotesSave>();
    assert_eq!(saves.len(), 2, "the refused draft was not offered back");
    assert!(saves[1]["id"].is_null() && saves[1].to_string().contains("Cairn"));
    assert_eq!(saves[1]["draftOf"], "n1");

    // Under another account, a refusal answered late is held: no offer,
    // nothing made under it, until the draft's own account is back.
    use crate::stores::accounts::tests::{account, list};
    let accounts = |active: &str| {
        list(vec![
            account("a", "Avery", active == "a", true),
            account("b", "Blair", active == "b", true),
        ])
    };
    stores
        .accounts
        .update(vcx, |a, cx| a.adopt(accounts("a"), cx));
    stores
        .navigation
        .update(vcx, |n, cx| n.open_item(AreaItem::Note("n1".into()), cx));
    vcx.run_until_parked();
    let pane = bench::pane(&area, vcx);
    let late = daemon.hold::<methods::NotesSave>();
    pane.update(vcx, |p, cx| {
        p.editor.update(cx, |e, cx| e.insert_text("Ledge ", cx));
        p.save_now(cx);
    });
    drop(pane);
    stores
        .accounts
        .update(vcx, |a, cx| a.adopt(accounts("b"), cx));
    stores
        .navigation
        .update(vcx, |n, cx| n.open_item(AreaItem::AllNotes, cx));
    vcx.run_until_parked();
    drop(late);
    vcx.run_until_parked();
    let made = |daemon: &crate::stores::rpc::fake::FakeDaemon| {
        daemon
            .calls::<methods::NotesSave>()
            .iter()
            .filter(|s| s["id"].is_null() && s.to_string().contains("Ledge"))
            .count()
    };
    assert_eq!(
        made(&daemon),
        0,
        "account A's draft was made into a note under B"
    );
    stores
        .accounts
        .update(vcx, |a, cx| a.adopt(accounts("a"), cx));
    vcx.run_until_parked();
    assert_eq!(
        made(&daemon),
        1,
        "the draft was not offered once its account was back"
    );

    // The question answered after another account became active sends
    // the draft nowhere; it is offered again under its own account.
    stores
        .navigation
        .update(vcx, |n, cx| n.open_item(AreaItem::Note("n1".into()), cx));
    vcx.run_until_parked();
    let pane = bench::pane(&area, vcx);
    let late = daemon.hold::<methods::NotesSave>();
    pane.update(vcx, |p, cx| {
        p.editor.update(cx, |e, cx| e.insert_text("Scree ", cx));
        p.save_now(cx);
    });
    // The refusal comes in and the question goes up; account B becomes
    // active before it is answered.
    let s = stores.clone();
    vcx.update(|_, cx| {
        cx.subscribe(&pane, move |pane, e: &PaneEvent, cx| {
            if *e == PaneEvent::Settled && pane.read(cx).has_refused_draft() {
                s.accounts.update(cx, |a, cx| {
                    a.adopt(
                        list(vec![
                            account("a", "Avery", false, true),
                            account("b", "Blair", true, true),
                        ]),
                        cx,
                    )
                });
            }
        })
        .detach()
    });
    drop(pane);
    stores
        .navigation
        .update(vcx, |n, cx| n.open_item(AreaItem::AllNotes, cx));
    vcx.run_until_parked();
    drop(late);
    vcx.run_until_parked();
    let scree = |daemon: &crate::stores::rpc::fake::FakeDaemon| {
        daemon
            .calls::<methods::NotesSave>()
            .iter()
            .filter(|s| s["id"].is_null() && s.to_string().contains("Scree"))
            .count()
    };
    assert_eq!(
        scree(&daemon),
        0,
        "an answer given under account B made A's draft a note"
    );
    stores
        .accounts
        .update(vcx, |a, cx| a.adopt(accounts("a"), cx));
    vcx.run_until_parked();
    assert_eq!(
        scree(&daemon),
        1,
        "the held draft was not offered again under A"
    );

    // conduitd is already on B while the desktop still shows A (the
    // switch's answer not in yet): answering A's recovery then makes no
    // note under B; the draft stays held and is offered again under A.
    use std::sync::Arc;
    use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
    let on_b = Arc::new(AtomicBool::new(false));
    let made_under_b = Arc::new(AtomicUsize::new(0));
    let (b, made) = (on_b.clone(), made_under_b.clone());
    daemon.on::<methods::NotesSave>(move |p| {
        if p["id"].is_string() {
            let mut e = conduit_daemon::protocol::error("conflict", "read-only now");
            e.args.insert("reason".into(), "readOnly".into());
            return Err(e);
        }
        if b.load(Ordering::SeqCst) {
            if p["accountId"].as_str().is_some_and(|a| a != "b") {
                let mut e =
                    conduit_daemon::protocol::error("auth.sessionExpired", "another account");
                e.args.insert("reason".into(), "account".into());
                return Err(e);
            }
            made.fetch_add(1, Ordering::SeqCst);
        }
        Ok(serde_json::to_value(bench::detail("n3", "main", "kept")).unwrap())
    });
    let talus = |daemon: &crate::stores::rpc::fake::FakeDaemon, account: Option<&str>| {
        daemon
            .calls::<methods::NotesSave>()
            .iter()
            .filter(|s| {
                s["id"].is_null()
                    && s.to_string().contains("Talus")
                    && s["accountId"].as_str() == account
            })
            .count()
    };
    stores
        .navigation
        .update(vcx, |n, cx| n.open_item(AreaItem::Note("n1".into()), cx));
    vcx.run_until_parked();
    let pane = bench::pane(&area, vcx);
    let late = daemon.hold::<methods::NotesSave>();
    pane.update(vcx, |p, cx| {
        p.editor.update(cx, |e, cx| e.insert_text("Talus ", cx));
        p.save_now(cx);
    });
    let weak = pane.downgrade();
    drop(pane);
    stores
        .navigation
        .update(vcx, |n, cx| n.open_item(AreaItem::AllNotes, cx));
    vcx.run_until_parked();
    on_b.store(true, Ordering::SeqCst);
    drop(late);
    vcx.run_until_parked();
    assert_eq!(
        made_under_b.load(Ordering::SeqCst),
        0,
        "account A's draft was made into a note under B"
    );
    let held = weak.upgrade().expect("the draft was dropped");
    assert!(held.read_with(vcx, |p, _| p.has_refused_draft()));
    drop(held);
    // The switch's answer, then account A again.
    stores
        .accounts
        .update(vcx, |a, cx| a.adopt(accounts("b"), cx));
    vcx.run_until_parked();
    on_b.store(false, Ordering::SeqCst);
    stores
        .accounts
        .update(vcx, |a, cx| a.adopt(accounts("a"), cx));
    vcx.run_until_parked();
    assert_eq!(made_under_b.load(Ordering::SeqCst), 0);
    assert_eq!(
        talus(&daemon, Some("a")),
        2,
        "the draft was not offered again under A (or not for A)"
    );

    // While the desktop's own switch is in flight, no recovery is
    // offered or answered: not this account yet.
    stores
        .navigation
        .update(vcx, |n, cx| n.open_item(AreaItem::Note("n1".into()), cx));
    vcx.run_until_parked();
    let pane = bench::pane(&area, vcx);
    let late = daemon.hold::<methods::NotesSave>();
    pane.update(vcx, |p, cx| {
        p.editor.update(cx, |e, cx| e.insert_text("Scarp ", cx));
        p.save_now(cx);
    });
    drop(pane);
    stores
        .navigation
        .update(vcx, |n, cx| n.open_item(AreaItem::AllNotes, cx));
    vcx.run_until_parked();
    daemon.returns::<methods::AccountsSwitch>(conduit_protocol::AccountChangeResult {
        outcome: conduit_protocol::AccountChangeOutcome::Done,
        accounts: accounts("b"),
        leaving: None,
    });
    let switching = daemon.hold::<methods::AccountsSwitch>();
    stores.accounts.update(vcx, |a, cx| {
        a.change(
            crate::stores::accounts::AccountChange::Switch {
                account_id: "b".into(),
            },
            false,
            cx,
        )
        .detach()
    });
    drop(late);
    vcx.run_until_parked();
    let scarp = |daemon: &crate::stores::rpc::fake::FakeDaemon| {
        daemon
            .calls::<methods::NotesSave>()
            .iter()
            .filter(|s| s["id"].is_null() && s.to_string().contains("Scarp"))
            .count()
    };
    assert_eq!(
        scarp(&daemon),
        0,
        "a recovery was offered while the switch was in flight"
    );
    drop(switching);
    vcx.run_until_parked();
    stores
        .accounts
        .update(vcx, |a, cx| a.adopt(accounts("a"), cx));
    vcx.run_until_parked();
    assert_eq!(
        scarp(&daemon),
        1,
        "the draft was not offered once A was back"
    );
}

/// A note's draft that conduitd refuses because another account is
/// active now stays with its pane (never saved to the new account, not
/// tried again meanwhile), and is saved once its own account is back.
#[gpui_kit::test]
fn a_draft_refused_for_another_account_waits_for_its_account(cx: &mut gpui_kit::TestAppContext) {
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
    let refuse = std::sync::Arc::new(std::sync::atomic::AtomicBool::new(true));
    let r = refuse.clone();
    daemon.on::<methods::NotesSave>(move |p| {
        if r.load(std::sync::atomic::Ordering::SeqCst) {
            let mut e = conduit_daemon::protocol::error("auth.sessionExpired", "another account");
            e.args.insert("reason".into(), "account".into());
            return Err(e);
        }
        let page = p["pageId"].as_str().unwrap_or("main").to_string();
        Ok(serde_json::to_value(bench::detail("n1", &page, "kept")).unwrap())
    });
    // Account B may have opened the same (shared) note: conduitd would
    // take the save. The pane sends none while B is active.
    refuse.store(false, std::sync::atomic::Ordering::SeqCst);
    pane.update(vcx, |p, cx| {
        p.editor.update(cx, |e, cx| e.insert_text("Cairn ", cx))
    });
    let weak = pane.downgrade();
    drop(pane);
    stores
        .accounts
        .update(vcx, |a, cx| a.adopt(accounts("b"), cx));
    stores
        .navigation
        .update(vcx, |n, cx| n.open_item(AreaItem::AllNotes, cx));
    vcx.run_until_parked();
    vcx.executor().advance_clock(RETRY_DELAY * 3);
    vcx.run_until_parked();
    assert_eq!(
        daemon.calls::<methods::NotesSave>().len(),
        0,
        "account A's draft was sent while account B was active"
    );
    assert!(weak.upgrade().is_some(), "the held draft was dropped");
    // Another person has account B now: A's words are still A's.
    vcx.update(|_, cx| crate::stores::chat_list::another_person(&stores, cx));
    vcx.run_until_parked();
    assert!(
        weak.upgrade().is_some(),
        "A's draft went with another person's sign-in to B"
    );
    // Account A again: the draft is saved, under it.
    stores
        .accounts
        .update(vcx, |a, cx| a.adopt(accounts("a"), cx));
    vcx.run_until_parked();
    let saves = daemon.calls::<methods::NotesSave>();
    assert_eq!(
        saves.len(),
        1,
        "the draft was not saved once its account was back"
    );
    assert!(saves[0].to_string().contains("Cairn"));

    // A save sent under A that conduitd refused as another account's
    // (B active by then), the refusal answered only once A is back: the
    // draft is tried again under A, not held for good.
    stores
        .navigation
        .update(vcx, |n, cx| n.open_item(AreaItem::Note("n1".into()), cx));
    vcx.run_until_parked();
    let pane = bench::pane(&area, vcx);
    refuse.store(true, std::sync::atomic::Ordering::SeqCst);
    let late = daemon.hold::<methods::NotesSave>();
    pane.update(vcx, |p, cx| {
        p.editor.update(cx, |e, cx| e.insert_text("Ledge ", cx));
        p.save_now(cx);
    });
    drop(pane);
    stores
        .accounts
        .update(vcx, |a, cx| a.adopt(accounts("b"), cx));
    stores
        .navigation
        .update(vcx, |n, cx| n.open_item(AreaItem::AllNotes, cx));
    vcx.run_until_parked();
    stores
        .accounts
        .update(vcx, |a, cx| a.adopt(accounts("a"), cx));
    vcx.run_until_parked();
    drop(late);
    vcx.run_until_parked();
    refuse.store(false, std::sync::atomic::Ordering::SeqCst);
    vcx.executor().advance_clock(RETRY_DELAY);
    vcx.run_until_parked();
    let saves = daemon.calls::<methods::NotesSave>();
    assert!(
        saves
            .last()
            .is_some_and(|s| s.to_string().contains("Ledge"))
            && saves.len() == 3,
        "the draft stayed held with its account back: {} saves",
        saves.len()
    );
}

/// Quit saves the note's unsaved text first: the app quits (and the
/// daemon stops) only once the save has landed, or after 3 s at most.
#[gpui_kit::test]
fn quit_waits_for_the_notes_save(cx: &mut gpui_kit::TestAppContext) {
    let (daemon, _stores, area, vcx) = bench::open(cx);
    let pane = bench::pane(&area, vcx);
    daemon.on::<methods::NotesSave>(|p| {
        let page = p["pageId"].as_str().unwrap_or("main").to_string();
        Ok(serde_json::to_value(bench::detail("n1", &page, "kept")).unwrap())
    });
    let quits = Rc::new(std::cell::Cell::new(0));
    let quit = |vcx: &mut gpui_kit::VisualTestContext| {
        let q = quits.clone();
        vcx.update(|_, cx| {
            crate::views::sheet::quit_with(cx, Rc::new(move |_| q.set(q.get() + 1)))
        });
    };
    // Typed just now: the autosave pause has not passed.
    let held = daemon.hold::<methods::NotesSave>();
    pane.update(vcx, |p, cx| {
        p.editor.update(cx, |e, cx| e.insert_text("Cairn ", cx))
    });
    quit(vcx);
    vcx.run_until_parked();
    assert_eq!(
        daemon.calls::<methods::NotesSave>().len(),
        1,
        "Quit did not save the note"
    );
    assert_eq!(quits.get(), 0, "the app quit before the note's save landed");
    drop(held);
    vcx.run_until_parked();
    assert_eq!(quits.get(), 1);

    // A save that never answers holds Quit back 3 s at most.
    let held = daemon.hold::<methods::NotesSave>();
    pane.update(vcx, |p, cx| {
        p.editor.update(cx, |e, cx| e.insert_text("again ", cx))
    });
    quit(vcx);
    vcx.run_until_parked();
    assert_eq!(quits.get(), 1);
    vcx.executor().advance_clock(Duration::from_secs(3));
    vcx.run_until_parked();
    assert_eq!(
        quits.get(),
        2,
        "a save that never answered kept the app from quitting"
    );
    drop(held);
    vcx.run_until_parked();

    // A dictation still finishing on a saved note: Quit waits for its
    // last words and their save.
    pane.update(vcx, |p, _| {
        p.run = Some(DictationRun {
            anchor: 0,
            len: 0,
            started: false,
            revision: 0,
        })
    });
    quit(vcx);
    vcx.run_until_parked();
    assert_eq!(
        quits.get(),
        2,
        "Quit went before the dictation's last words"
    );
    pane.update(vcx, |p, cx| {
        p.on_dictation(
            &DictationEvent::Text {
                text: "summit".into(),
                done: true,
            },
            cx,
        );
        p.on_dictation(&DictationEvent::Ended { restore: false }, cx);
    });
    vcx.run_until_parked();
    assert_eq!(quits.get(), 3);
    assert!(
        daemon
            .calls::<methods::NotesSave>()
            .last()
            .is_some_and(|s| s.to_string().contains("summit"))
    );

    // A recording on its way to conduitd: Quit waits until it has it.
    daemon.returns::<methods::NotesAddRecording>(conduit_protocol::NoteRecordings {
        note_id: "n1".into(),
        recordings: vec![],
    });
    let handing = daemon.hold::<methods::NotesAddRecording>();
    pane.update(vcx, |p, cx| {
        p.keep_recording("/tmp/take.wav".into(), "main".into(), cx)
    });
    quit(vcx);
    vcx.run_until_parked();
    assert_eq!(
        quits.get(),
        3,
        "Quit went before conduitd had the recording"
    );
    drop(handing);
    vcx.run_until_parked();
    assert_eq!(quits.get(), 4);
}

/// A dictation still finishing when the note is left keeps the pane
/// until it ends: its last words are saved, then the pane goes.
#[gpui_kit::test]
fn a_note_left_while_dictating_stays_until_the_words_are_in(cx: &mut gpui_kit::TestAppContext) {
    use crate::stores::navigation::AreaItem;
    let (daemon, stores, area, vcx) = bench::open(cx);
    daemon.on::<methods::NotesSave>(|p| {
        let page = p["pageId"].as_str().unwrap_or("main").to_string();
        Ok(serde_json::to_value(bench::detail("n1", &page, "kept")).unwrap())
    });
    let pane = bench::pane(&area, vcx);
    pane.update(vcx, |p, _| {
        p.run = Some(DictationRun {
            anchor: 0,
            len: 0,
            started: false,
            revision: 0,
        })
    });
    stores
        .navigation
        .update(vcx, |n, cx| n.open_item(AreaItem::AllNotes, cx));
    vcx.run_until_parked();
    let weak = pane.downgrade();
    drop(pane);
    let pane = weak
        .upgrade()
        .expect("the pane went before its dictation ended");
    pane.update(vcx, |p, cx| {
        p.on_dictation(
            &DictationEvent::Text {
                text: "summit".into(),
                done: true,
            },
            cx,
        );
        p.on_dictation(&DictationEvent::Ended { restore: false }, cx);
    });
    vcx.run_until_parked();
    let saved = daemon.calls::<methods::NotesSave>();
    assert!(
        saved
            .last()
            .is_some_and(|s| s.to_string().contains("summit")),
        "the dictation's words were not saved: {saved:?}"
    );
    drop(pane);
    vcx.executor().advance_clock(SAVE_DELAY);
    vcx.run_until_parked();
    assert!(
        weak.upgrade().is_none(),
        "the pane stayed once its words were in"
    );
}

/// Show Draft, chosen while another note is shown with unsaved text:
/// that note is left the usual way (saved) before the draft comes back.
#[gpui_kit::test]
fn show_draft_saves_the_note_shown_first(cx: &mut gpui_kit::TestAppContext) {
    use crate::stores::navigation::AreaItem;
    let (daemon, stores, area, vcx) = bench::open(cx);
    vcx.update(|_, cx| cx.set_global(crate::shell::sheet::AutoAnswer(Some(false))));
    daemon.on::<methods::NotesSave>(|p| {
        let id = p["id"].as_str().unwrap_or("n9").to_string();
        if id == "n1" {
            let mut e = conduit_daemon::protocol::error("conflict", "read-only now");
            e.args.insert("reason".into(), "readOnly".into());
            return Err(e);
        }
        Ok(serde_json::to_value(bench::detail(&id, "main", "kept")).unwrap())
    });
    let pane = bench::pane(&area, vcx);
    let late = daemon.hold::<methods::NotesSave>();
    pane.update(vcx, |p, cx| {
        let mut copied = bench::detail("n1", "main", "Ridge at dawn");
        copied.conflict_copy_id = Some("c5".into());
        (copied.conflict_copy_fill, copied.conflict_fills) = (Some(6), Some(6));
        p.copy.named(&copied);
        assert!(p.copy.shown());
        p.editor.update(cx, |e, cx| e.insert_text("Cairn ", cx));
        p.save_now(cx);
    });
    drop(pane);
    stores
        .navigation
        .update(vcx, |n, cx| n.open_item(AreaItem::Note("n2".into()), cx));
    vcx.run_until_parked();
    let shown = bench::pane(&area, vcx);
    shown.update(vcx, |p, cx| {
        p.editor.update(cx, |e, cx| e.insert_text("Basalt ", cx))
    });
    drop(shown);
    // A's refusal comes in; Show Draft brings A back over B.
    drop(late);
    vcx.run_until_parked();
    assert!(
        daemon
            .calls::<methods::NotesSave>()
            .iter()
            .any(|s| s["id"] == "n2" && s.to_string().contains("Basalt")),
        "the note shown lost its unsaved text to Show Draft"
    );
    let back = bench::pane(&area, vcx);
    back.read_with(vcx, |p, _| {
        assert_eq!(p.note_id(), "n1");
        assert!(!p.copy.shown(), "the line of before it was left");
    });
}

/// Two refreshes answered in reverse order: the older answer, coming
/// last, does not replace what the newer one brought.
#[gpui_kit::test]
fn the_newest_refresh_wins(cx: &mut gpui_kit::TestAppContext) {
    let (daemon, _stores, area, vcx) = bench::open(cx);
    let pane = bench::pane(&area, vcx);
    let text = std::sync::Arc::new(std::sync::Mutex::new("Ridge at dusk".to_string()));
    let t = text.clone();
    daemon.on::<methods::NotesGet>(move |p| {
        let id = p["id"].as_str().unwrap_or("n1");
        let body = t.lock().unwrap().clone();
        Ok(serde_json::to_value(conduit_protocol::NoteResult {
            note: Some(bench::detail(id, "main", &body)),
        })
        .unwrap())
    });
    let older = daemon.hold_one::<methods::NotesGet>(0);
    pane.update(vcx, |p, cx| p.changed_elsewhere(cx));
    vcx.run_until_parked();
    *text.lock().unwrap() = "Ridge at night".into();
    pane.update(vcx, |p, cx| p.changed_elsewhere(cx));
    vcx.run_until_parked();
    assert_eq!(bench::text(&pane, vcx), "Ridge at night");
    // The older answer, as the server had it then.
    *text.lock().unwrap() = "Ridge at dusk".into();
    older.release();
    vcx.run_until_parked();
    assert_eq!(
        bench::text(&pane, vcx),
        "Ridge at night",
        "an older refresh replaced a newer one"
    );
}

/// A refresh asked before a newer title was saved brings the old title
/// back to nothing: the title saved stays (and a later save keeps it).
#[gpui_kit::test]
fn a_late_refresh_keeps_a_newer_saved_title(cx: &mut gpui_kit::TestAppContext) {
    let (daemon, _stores, area, vcx) = bench::open(cx);
    let pane = bench::pane(&area, vcx);
    daemon.on::<methods::NotesSave>(|p| {
        let page = p["pageId"].as_str().unwrap_or("main").to_string();
        Ok(serde_json::to_value(bench::detail("n1", &page, "Ridge at dawn")).unwrap())
    });
    let refresh = daemon.hold_one::<methods::NotesGet>(0);
    pane.update(vcx, |p, cx| p.changed_elsewhere(cx));
    vcx.run_until_parked();
    pane.update_in(vcx, |p, window, cx| {
        p.title
            .update(cx, |t, cx| t.set_value("Trail log, ridge", window, cx));
        p.save_now(cx);
    });
    vcx.run_until_parked();
    refresh.release();
    vcx.run_until_parked();
    assert_eq!(
        pane.read_with(vcx, |p, cx| p.title.read(cx).value().to_string()),
        "Trail log, ridge",
        "a refresh older than the title's save put the old title back"
    );
}

/// Answers for a page the pane no longer shows are let go: a refresh
/// of the page left, and an older page load answering after a newer
/// one, leave the page shown as it is.
#[gpui_kit::test]
fn a_page_left_takes_no_late_answer(cx: &mut gpui_kit::TestAppContext) {
    let (daemon, _stores, area, vcx) = bench::open(cx);
    let pane = bench::pane(&area, vcx);
    assert_eq!(bench::text(&pane, vcx), "Ridge at dawn");
    // The main page's refresh is held; page 2 opens meanwhile.
    let refresh = daemon.hold_one::<methods::NotesGet>(0);
    pane.update(vcx, |p, cx| p.changed_elsewhere(cx));
    vcx.run_until_parked();
    pane.update_in(vcx, |p, window, cx| p.show_page("p2".into(), window, cx));
    vcx.run_until_parked();
    assert_eq!(bench::text(&pane, vcx), "Second page");
    refresh.release();
    vcx.run_until_parked();
    assert_eq!(
        bench::text(&pane, vcx),
        "Second page",
        "the page left's refresh replaced the page shown"
    );
    // Page 3 is asked for, held; page 1 then answers first... the
    // older load must not win over the newer one.
    let older = daemon.hold_one::<methods::NotesGet>(0);
    pane.update_in(vcx, |p, window, cx| p.show_page("p3".into(), window, cx));
    vcx.run_until_parked();
    pane.update_in(vcx, |p, window, cx| {
        p.open_page(Some("main".into()), window, cx)
    });
    vcx.run_until_parked();
    assert_eq!(bench::text(&pane, vcx), "Ridge at dawn");
    older.release();
    vcx.run_until_parked();
    assert_eq!(
        bench::text(&pane, vcx),
        "Ridge at dawn",
        "an older page load replaced the newer page"
    );

    // A dictation still finishing: the page changes once its last words
    // are in (and saved) on the page they were said on.
    daemon.on::<methods::NotesSave>(|p| {
        let page = p["pageId"].as_str().unwrap_or("main").to_string();
        Ok(serde_json::to_value(bench::detail("n1", &page, "kept")).unwrap())
    });
    pane.update(vcx, |p, cx| {
        let end = p.editor.read(cx).doc.plain_text().len();
        p.run = Some(DictationRun {
            anchor: end,
            len: 0,
            started: false,
            revision: p.editor.read(cx).revision(),
        })
    });
    pane.update_in(vcx, |p, window, cx| p.show_page("p2".into(), window, cx));
    vcx.run_until_parked();
    assert_eq!(
        bench::text(&pane, vcx),
        "Ridge at dawn",
        "the page changed before the dictation's last words were in"
    );
    pane.update(vcx, |p, cx| {
        p.on_dictation(
            &DictationEvent::Text {
                text: "summit".into(),
                done: true,
            },
            cx,
        );
        p.on_dictation(&DictationEvent::Ended { restore: false }, cx);
    });
    vcx.run_until_parked();
    assert_eq!(bench::text(&pane, vcx), "Second page");
    let saves = daemon.calls::<methods::NotesSave>();
    let last = saves.last().map(|s| s.to_string()).unwrap_or_default();
    assert!(
        last.contains("summit") && last.contains("\"pageId\":\"main\""),
        "the last words were not saved on their own page: {last}"
    );
    // One that never ends holds the page change back 3 s at most, and
    // says nothing more after it.
    pane.update(vcx, |p, cx| {
        p.run = Some(DictationRun {
            anchor: 0,
            len: 0,
            started: false,
            revision: p.editor.read(cx).revision(),
        })
    });
    pane.update_in(vcx, |p, window, cx| p.show_page("p3".into(), window, cx));
    vcx.run_until_parked();
    assert_eq!(bench::text(&pane, vcx), "Second page");
    vcx.executor().advance_clock(RUN_END_WAIT);
    vcx.run_until_parked();
    assert_eq!(bench::text(&pane, vcx), "Third page");
    assert!(pane.read_with(vcx, |p, _| p.run.is_none()));
}

/// Typing while a dictation runs ends it: its later words never
/// overwrite what was typed, and a start left inside a character by an
/// edit before it panics nothing.
#[gpui_kit::test]
fn typing_during_a_dictation_ends_it_and_keeps_the_typing(cx: &mut gpui_kit::TestAppContext) {
    let (_daemon, _stores, area, vcx) = bench::open(cx);
    let pane = bench::pane(&area, vcx);
    let say = |pane: &Entity<NotePane>, text: &str, vcx: &mut gpui_kit::VisualTestContext| {
        pane.update(vcx, |p, cx| {
            p.on_dictation(
                &DictationEvent::Text {
                    text: text.into(),
                    done: false,
                },
                cx,
            )
        });
        vcx.run_until_parked();
    };
    // A start left inside "é" (byte 2).
    pane.update(vcx, |p, cx| {
        p.editor.update(cx, |e, cx| {
            e.set_doc(
                Doc::from_ops(&[serde_json::json!({ "insert": "aéb\n" })]),
                true,
                cx,
            )
        });
    });
    vcx.run_until_parked();
    pane.update(vcx, |p, _| {
        p.run = Some(DictationRun {
            anchor: 2,
            len: 0,
            started: false,
            revision: 0,
        })
    });
    say(&pane, "summit", vcx);
    assert!(bench::text(&pane, vcx).contains("summit"));

    // Words in, then typing before them: the next words leave it be.
    pane.update(vcx, |p, cx| {
        p.editor.update(cx, |e, cx| {
            e.set_doc(
                Doc::from_ops(&[serde_json::json!({ "insert": "Ridge\n" })]),
                true,
                cx,
            );
            e.select_to(super::super::super::doc::Pos::new(0, 5), false, cx);
        });
    });
    vcx.run_until_parked();
    pane.update(vcx, |p, _| {
        p.run = Some(DictationRun {
            anchor: 5,
            len: 0,
            started: false,
            revision: 0,
        })
    });
    say(&pane, "summit", vcx);
    assert_eq!(bench::text(&pane, vcx), "Ridge summit");
    pane.update(vcx, |p, cx| {
        p.editor.update(cx, |e, cx| {
            e.select_to(super::super::super::doc::Pos::new(0, 0), false, cx);
            e.insert_text("Éa ", cx);
        })
    });
    vcx.run_until_parked();
    say(&pane, "summit peak", vcx);
    assert_eq!(
        bench::text(&pane, vcx),
        "Éa Ridge summit",
        "the dictation's words went over what was typed"
    );
}

/// A save's answer can hold a text and a title written elsewhere, which the
/// editor doesn't show: the next save still says what it shows, with the
/// files the page gained, so that conduitd keeps the other text.
#[gpui_kit::test]
fn a_save_names_what_the_editor_shows(cx: &mut gpui_kit::TestAppContext) {
    let (daemon, _stores, area, vcx) = bench::open(cx);
    let pane = bench::pane(&area, vcx);
    daemon.on::<methods::NotesSave>(|_| {
        let mut stored = bench::detail("n1", "main", "From elsewhere");
        stored.summary.title = "Also from there".into();
        stored.ops.push(serde_json::json!({
            "insert": "map", "attributes": { "link": "/api/v1/files/f1/content" }
        }));
        stored.ops.push(serde_json::json!({ "insert": "\n" }));
        Ok(serde_json::to_value(stored).unwrap())
    });
    // A rename, then an edit.
    pane.update_in(vcx, |p, window, cx| {
        p.title
            .update(cx, |t, cx| t.set_value("Trail log, ridge", window, cx));
        p.save_now(cx);
    });
    vcx.run_until_parked();
    pane.update(vcx, |p, cx| {
        p.editor.update(cx, |e, cx| e.insert_text("Cairn ", cx));
        p.save_now(cx);
    });
    vcx.run_until_parked();

    let saves = daemon.calls::<methods::NotesSave>();
    let base = |i: usize| {
        let ops: Vec<Value> = serde_json::from_value(saves[i]["baseOps"].clone()).unwrap();
        (
            saves[i]["baseTitle"].as_str().unwrap().to_string(),
            Doc::from_ops(&ops).plain_text(),
        )
    };
    assert_eq!(base(0), ("Trail log".into(), "Ridge at dawn".into()));
    let (title, text) = base(1);
    assert_eq!(title, "Trail log, ridge");
    assert!(
        text.starts_with("Ridge at dawn") && text.contains("map"),
        "{text}"
    );
    let (_, text) = base(saves.len() - 1);
    assert!(!text.contains("elsewhere"), "{text}");
}

/// A file uploaded for account A is attached while A is the one in use, also
/// when another account is being removed as it is up. A switch is waited for.
#[gpui_kit::test]
fn an_upload_outlasts_a_change_of_another_account(cx: &mut gpui_kit::TestAppContext) {
    use crate::stores::accounts::AccountChange;
    use crate::stores::accounts::tests::{account, list};
    let accounts = |active: &str| {
        list(vec![
            account("a", "Ada", active == "a", true),
            account("b", "Ben", active == "b", true),
        ])
    };
    let (daemon, stores, _area, vcx) = bench::open(cx);
    let account_id = || "b".to_string();
    for (change, after, kept) in [
        (None, "a", true),
        (
            Some(AccountChange::Remove {
                account_id: account_id(),
            }),
            "a",
            true,
        ),
        (
            Some(AccountChange::Switch {
                account_id: account_id(),
            }),
            "b",
            false,
        ),
    ] {
        stores
            .accounts
            .update(vcx, |a, cx| a.adopt(accounts("a"), cx));
        let done = conduit_protocol::AccountChangeResult {
            outcome: conduit_protocol::AccountChangeOutcome::Done,
            accounts: accounts(after),
            leaving: None,
        };
        daemon.returns::<methods::AccountsList>(accounts(after));
        daemon.returns::<methods::AccountsRemove>(done.clone());
        daemon.returns::<methods::AccountsSwitch>(done);
        let holds = (
            daemon.hold::<methods::AccountsRemove>(),
            daemon.hold::<methods::AccountsSwitch>(),
        );
        let waits = change.is_some();
        if let Some(change) = change {
            stores
                .accounts
                .update(vcx, |a, cx| a.change(change, false, cx).detach());
        }
        let store = stores.accounts.clone();
        let said = std::rc::Rc::new(std::cell::Cell::new(None));
        let tell = said.clone();
        vcx.update(|_, cx| {
            cx.spawn(async move |cx: &mut AsyncApp| {
                tell.set(Some(files::still_in_use(&store, Some("a"), cx).await));
            })
            .detach()
        });
        vcx.run_until_parked();
        assert_eq!(said.get(), (!waits).then_some(true), "{after}");
        drop(holds);
        vcx.run_until_parked();
        assert_eq!(said.get(), Some(kept), "{after}");
    }
}

/// The note is gone, and only its title was changed here: nothing is saved,
/// and the pane says that it is gone rather than trying again.
#[gpui_kit::test]
fn a_new_title_of_a_note_that_is_gone_is_not_tried_again(cx: &mut gpui_kit::TestAppContext) {
    let (daemon, _stores, area, vcx) = bench::open(cx);
    daemon.on::<methods::NotesSave>(|_| {
        let mut e = conduit_daemon::protocol::error("resource.notFound", "gone");
        e.args.insert("reason".into(), "note".into());
        Err(e)
    });
    let pane = bench::pane(&area, vcx);
    pane.update_in(vcx, |p, window, cx| {
        let focus = p.title.read(cx).focus_handle(cx);
        window.focus(&focus, cx);
    });
    vcx.simulate_keystrokes("end");
    vcx.simulate_input(" two");
    vcx.executor().advance_clock(SAVE_DELAY);
    vcx.run_until_parked();
    vcx.executor().advance_clock(RETRY_DELAY);
    vcx.run_until_parked();
    assert_eq!(daemon.calls::<methods::NotesSave>().len(), 1);
    pane.read_with(vcx, |p, cx| {
        assert_eq!(p.load, Load::Missing);
        assert!(!p.dirty(cx) && !p.is_busy());
    });
}

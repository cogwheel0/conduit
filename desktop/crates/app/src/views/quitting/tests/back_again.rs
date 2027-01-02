//! The same person is back, or somebody is known by now: what waited meets what is there.

use super::*;
use crate::stores::chat::typed_edits;
use crate::stores::settings::SettingsStore;

/// Avery is there, known by the drafts that were read.
fn avery(cx: &mut TestAppContext) -> (FakeDaemon, Stores, &mut VisualTestContext) {
    let (daemon, stores, vcx) = start(cx);
    reads(&daemon, "Avery", "", "averys", vcx);
    comes(&daemon, &stores, "Avery", "one", vcx);
    reads(&daemon, "Avery", "one", "averys", vcx);
    follows(&stores, vcx);
    (daemon, stores, vcx)
}

/// The chat pane's part.
fn follows(stores: &Stores, vcx: &mut VisualTestContext) {
    vcx.update(|_, cx| {
        let typist = Typist::now(stores.accounts.read(cx), cx);
        held_edits_follow(typist, cx);
    });
}

fn types_in(store: &Entity<ChatStore>, key: &str, words: &[&str], vcx: &mut VisualTestContext) {
    for text in words {
        store.update(vcx, |s, cx| s.set_question_edit(key, text.to_string(), cx));
    }
}

/// A chat that stays open over a new sign-in of the same person goes on keeping what is
/// typed there.
#[gpui_kit::test]
fn an_open_chat_goes_on_keeping_edits(cx: &mut TestAppContext) {
    let (daemon, stores, vcx) = avery(cx);
    let store = chat(&daemon, vcx);
    types_in(&store, "u1", &["When does it cool?"], vcx);
    comes(&daemon, &stores, "Avery", "two", vcx);
    follows(&stores, vcx);
    types_in(&store, "u1", &["When does kiln B cool?"], vcx);
    reads(&daemon, "Avery", "two", "averys", vcx);
    follows(&stores, vcx);
    store.update(vcx, |s, cx| s.meet_held_edits(cx));
    assert_eq!(quits(false, vcx), (1, false), "typed meanwhile");
    types_in(&store, "u1", &["When does kiln C cool?"], vcx);
    drop(store);
    let store = chat(&daemon, vcx);
    assert_eq!(question(&store, vcx).unwrap(), "When does kiln C cool?");

    // Somebody else's sign-in ends that.
    comes(&daemon, &stores, "Cleo", "three", vcx);
    reads(&daemon, "Cleo", "three", "cleos", vcx);
    follows(&stores, vcx);
    types_in(&store, "u1", &["When does kiln D cool?"], vcx);
    drop(store);
    assert_eq!(question(&chat(&daemon, vcx), vcx), None, "Cleo's");
}

/// Two messages of one chat, or of one channel, edited before and after it was known who is
/// there: both are kept, the newer one open.
#[gpui_kit::test]
fn edits_of_two_messages_are_both_kept(cx: &mut TestAppContext) {
    use crate::stores::channel::tests::{message, page};

    let (daemon, stores, vcx) = avery(cx);
    daemon.returns::<methods::ChannelsMessages>(page(
        vec![message("m2", 20, "Moss"), message("m1", 10, "Kelp")],
        false,
    ));
    let store = chat(&daemon, vcx);
    types_in(
        &store,
        "u1",
        &["When does it cool?", "When does kiln B cool?"],
        vcx,
    );
    drop(store);
    let edits = |id: &'static str, text: &'static str, vcx: &mut VisualTestContext| {
        let window = area(&stores, vcx);
        let pane = channel(&stores, &window, vcx);
        pane.update(vcx, |p, cx| {
            p.store.update(cx, |s, cx| {
                s.start_editing(Some(id.into()), false, cx);
                s.edits(id, text.into());
            })
        });
        drop((pane, window));
        released(vcx);
    };
    edits("m1", "Kelp, all of it", vcx);

    comes(&daemon, &stores, "Avery", "two", vcx);
    follows(&stores, vcx);
    let store = chat(&daemon, vcx);
    assert_eq!(question(&store, vcx), None, "nobody is known");
    types_in(
        &store,
        "u2",
        &["And the glaze?", "And the glaze kiln?"],
        vcx,
    );
    drop(store);
    edits("m2", "Moss, all of it", vcx);

    reads(&daemon, "Avery", "two", "averys", vcx);
    follows(&stores, vcx);
    let store = chat(&daemon, vcx);
    assert_eq!(question(&store, vcx).unwrap(), "And the glaze kiln?");
    let mut kept = vcx.update(|_, cx| typed_edits(None, cx));
    kept.sort();
    let both = [
        ("u1", "When does kiln B cool?"),
        ("u2", "And the glaze kiln?"),
    ];
    assert_eq!(
        kept,
        both.map(|(key, text)| ["c1", key, text].map(String::from))
    );
    let window = area(&stores, vcx);
    let pane = channel(&stores, &window, vcx);
    pane.read_with(vcx, |p, cx| {
        let store = p.store.read(cx);
        assert_eq!(store.edit().unwrap().0, "m2");
        let waiting = store.waiting_edits();
        assert_eq!(waiting.iter().map(|e| e.id()).collect::<Vec<_>>(), ["m1"]);
    });
    drop((pane, window));
}

/// While it isn't known who is there, a room's words wait for who typed them: Quit asks about
/// them, and Sign Out of another account leaves them.
#[gpui_kit::test]
fn a_rooms_words_that_wait_are_asked_about(cx: &mut TestAppContext) {
    let (daemon, stores, vcx) = avery(cx);
    let window = area(&stores, vcx);
    let pane = room(&stores, vcx);
    pane.update_in(vcx, |p, window, cx| {
        p.type_text("Who waters today?", window, cx)
    });
    drop(pane);
    comes(&daemon, &stores, "Avery", "two", vcx);
    assert_eq!(quits(false, vcx), (1, false));
    vcx.update(|_, cx| unsaved::forget(Some("b"), cx));
    reads(&daemon, "Avery", "two", "averys", vcx);
    let pane = room(&stores, vcx);
    let text = pane.read_with(vcx, |p, cx| p.text(cx));
    assert_eq!(text, "Who waters today?");
    vcx.update(|_, cx| unsaved::forget(Some("a"), cx));
    drop((pane, window));
}

/// A sheet opened before it is known who is there is filled in once it is, unless something
/// was typed in it by then.
#[gpui_kit::test]
fn an_open_sheet_gets_the_words_that_waited(cx: &mut TestAppContext) {
    for typed in ["", "Moon"] {
        let (daemon, stores, vcx) = avery(cx);
        let sheet = calendar(&stores, vcx);
        sheet.update_in(vcx, |s, window, cx| s.set_name("Tides", window, cx));
        drop(sheet);
        let main = vcx.update(|window, _| window.window_handle());
        vcx.update(|_, cx| sheet::goes_before(main, cx, |_| ()));
        vcx.run_until_parked();
        comes(&daemon, &stores, "Avery", "two", vcx);
        let sheet = calendar(&stores, vcx);
        sheet.update_in(vcx, |s, window, cx| s.set_name(typed, window, cx));
        reads(&daemon, "Avery", "two", "averys", vcx);
        let name = sheet.read_with(vcx, |s, cx| s.typed_name(cx));
        assert_eq!(name, if typed.is_empty() { "Tides" } else { typed });
        esc(&sheet, vcx);
    }
}

/// A channel that was left or deleted takes along what a window before kept of it.
#[gpui_kit::test]
fn a_channel_that_is_gone_isnt_asked_about(cx: &mut TestAppContext) {
    let (_, stores, vcx) = avery(cx);
    let window = area(&stores, vcx);
    let pane = channel(&stores, &window, vcx);
    edits(&pane, "Kelp, all of it", vcx);
    drop((pane, window));
    released(vcx);
    vcx.update(|_, cx| channels::forget(Some("b".into()), "c1", cx));
    assert_eq!(quits(false, vcx), (1, false), "another account's");
    vcx.update(|_, cx| channels::forget(Some("a".into()), "c1", cx));
    assert_eq!(quits(true, vcx), (0, true));
}

/// Discard is about what there was: a word typed since, as while the Admin Panel asks, is
/// asked about.
#[gpui_kit::test]
fn what_was_typed_after_discard_is_asked_about(cx: &mut TestAppContext) {
    let (daemon, _, vcx) = avery(cx);
    let store = chat(&daemon, vcx);
    types_in(
        &store,
        "u1",
        &["When does it cool?", "When does kiln B cool?"],
        vcx,
    );
    let told = vcx.update(|_, cx| super::super::unsaved(cx));
    for asks in [0, 1] {
        let (went, told) = (Rc::new(Cell::new(false)), told.clone());
        let done = went.clone();
        vcx.update(|_, cx| goes_on(Some(told), Rc::new(move |_| done.set(true)), cx));
        assert_eq!(answers(false, vcx), asks);
        vcx.run_until_parked();
        assert_eq!(went.get(), asks == 0);
        types_in(
            &store,
            "u2",
            &["And the glaze?", "And the glaze kiln?"],
            vcx,
        );
    }
}

/// Settings' pages are the Open WebUI account's, also while a LibreChat account has the
/// chats: a prompt typed there waits for that account.
#[gpui_kit::test]
fn a_prompt_waits_for_its_account_beside_librechat(cx: &mut TestAppContext) {
    let (daemon, stores, vcx) = avery(cx);
    let beside = |used: &str, vcx: &mut VisualTestContext| {
        let all = list(vec![
            account("a", "Avery", used == "a", true),
            account("b", "Blake", used == "b", true),
        ]);
        let mut now = crate::views::sheet::bench::libre_chat("robin");
        (now.accounts, now.active_account_id) = (all.accounts, all.active_account_id);
        now.in_charge = "robins".into();
        now.libre_chat_accounts = vec![on_libre_chat("robin", true)];
        // Settings reads the list again as it opens.
        daemon.returns::<methods::AccountsList>(now.clone());
        stores.accounts.update(vcx, |a, cx| a.adopt(now, cx));
        vcx.run_until_parked();
    };
    beside("a", vcx);
    let own = crate::temp_dir_kept_for_test().join("s.json");
    let own = vcx.new(|_| SettingsStore::load(own, false, vec![]));
    let s = stores.clone();
    let view = vcx.update(|window, cx| {
        let tab = crate::views::settings::Tab::Profile;
        cx.new(|cx| crate::views::settings::SettingsView::new(own, s, tab, window, cx))
    });
    let page = page_of(&view, vcx);
    types_prompt(&page, "Answer in metres", vcx);
    drop(page);
    beside("b", vcx);
    view.read_with(vcx, |v, _| {
        assert!(v.personalization.is_none(), "an open one")
    });
    let page = page_of(&view, vcx);
    vcx.run_until_parked();
    assert_eq!(prompt(&page, vcx), "", "Blake's");
    drop(page);
    let loses = |id: &str, cx: &gpui_kit::App| unsaved::any(Some(id), cx);
    vcx.update(|_, cx| assert!(loses("a", cx) && !loses("b", cx), "Sign Out"));
    beside("a", vcx);
    let page = page_of(&view, vcx);
    vcx.run_until_parked();
    assert_eq!(prompt(&page, vcx), "Answer in metres");
}

/// A memory's path counts with Advanced on, and the image model before the settings are
/// there; not while its save is out, and again once that was refused.
#[gpui_kit::test]
fn a_memorys_path_and_the_image_model_are_asked_about(cx: &mut TestAppContext) {
    let (daemon, stores, vcx) = avery(cx);
    let page = settings(&stores, vcx);
    let types =
        |field: fn(&PersonalizationPane) -> Entity<gpui_kit::component::input::InputState>,
         text: &str,
         vcx: &mut VisualTestContext| {
            page.update_in(vcx, |p, window, cx| {
                field(p).update(cx, |f, cx| f.set_value(text.to_string(), window, cx))
            });
        };
    types(|p| p.image_model.clone(), "vendor/first", vcx);
    assert_eq!(quits(false, vcx), (1, false), "before the settings");
    types(|p| p.image_model.clone(), "", vcx);
    let advanced = |on: bool, vcx: &mut VisualTestContext| {
        stores.app_settings.update(vcx, |s, cx| {
            let mut now = s.settings().clone();
            now.advanced_features_enabled = on;
            s.adopt(now, cx)
        });
        vcx.run_until_parked();
    };
    advanced(true, vcx);
    let memory = serde_json::from_value(json!({"id": "m", "content": "Boat", "path": "/home"}));
    let memory: conduit_protocol::MemoryDto = memory.unwrap();
    page.update_in(vcx, |p, window, cx| {
        p.open_editor(Some(&memory), window, cx)
    });
    assert_eq!(quits(true, vcx), (0, true), "opened");
    types(|p| p.memory_path.clone(), "/harbour", vcx);
    assert_eq!(quits(false, vcx), (1, false), "its path");
    advanced(false, vcx);
    assert_eq!(quits(true, vcx), (0, true), "not shown, nor sent");

    daemon
        .on::<methods::SettingsSet>(|_| Err(conduit_daemon::protocol::error("server.error", "no")));
    let held = daemon.hold::<methods::SettingsSet>();
    types(|p| p.image_model.clone(), "vendor/second", vcx);
    page.update(vcx, |p, cx| p.save_image_model(cx));
    assert_eq!(quits(true, vcx), (0, true), "on its way");
    held.release();
    vcx.run_until_parked();
    assert_eq!(quits(false, vcx), (1, false), "refused");
}

/// The main window is closed and opened again: a channel's edit is there at once, each time,
/// though the app holds the page before until the next one is there.
#[gpui_kit::test]
fn a_channels_edit_is_there_in_the_next_window(cx: &mut TestAppContext) {
    let (_, stores, vcx) = avery(cx);
    let mut held = None;
    let rounds = [
        (None, "Kelp, all of it"),
        (Some("Kelp, all of it"), "Kelp, most of it"),
        (Some("Kelp, most of it"), "Kelp, some of it"),
    ];
    for (found, types) in rounds {
        let temp = crate::temp_dir_kept_for_test().join("layout.json");
        let layout = vcx.new(|_| LayoutStore::load(temp));
        let s = stores.clone();
        let (page, vcx) =
            (vcx.cx).add_window_view(move |window, cx| AreaPane::new(s, layout, window, cx));
        let pane = channel(&stores, &page, vcx);
        assert_eq!(edited(&pane, vcx).as_deref(), found);
        // Only now the app lets go of the one before.
        held.replace(page);
        released(vcx);
        edits(&pane, types, vcx);
        drop(pane);
        vcx.update(|window, _| window.remove_window());
        vcx.run_until_parked();
    }
    drop(held);
}

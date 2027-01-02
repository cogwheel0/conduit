use std::cell::Cell;
use std::time::Duration;

use conduit_protocol::{ChannelSummary, methods};
use gpui_kit::{
    AppContext as _, Context, Entity, IntoElement, Modifiers, Render, TestAppContext,
    VisualTestContext, Window,
};
use serde_json::json;

use super::*;
use crate::shell::sheet::HeldAnswers;
use crate::stores::Stores;
use crate::stores::accounts::AccountChange;
use crate::stores::accounts::tests::{account, list};
use crate::stores::chat::{ChatStore, held_edits_follow};
use crate::stores::hermes_work::HermesWorkStore;
use crate::stores::layout::LayoutStore;
use crate::stores::navigation::AreaItem;
use crate::stores::rpc::fake::FakeDaemon;
use crate::stores::unsaved::{self, Typist};
use crate::views::calendar::new_calendar::{self, NewCalendarSheet};
use crate::views::channels::ChannelPane;
use crate::views::channels::form::{self, ChannelForm};
use crate::views::hermes_room::HermesRoomPane;
use crate::views::hermes_work_sheet::{self, BackgroundWorkSheet};
use crate::views::panes::{AreaPane, channels};
use crate::views::settings::personalization::PersonalizationPane;
use crate::views::sheet::{SheetBody, bench::bench};
use crate::views::workspace::kept;

mod back_again;

fn start(cx: &mut TestAppContext) -> (FakeDaemon, Stores, &mut VisualTestContext) {
    let (daemon, stores, vcx) = bench(cx);
    vcx.update(|window, cx| {
        cx.set_global(HeldAnswers::default());
        window.activate_window();
        // They tell Quit of refused words.
        crate::stores::prompts::wire(&stores, cx);
        crate::stores::profile::wire(&stores, cx);
    });
    let message = crate::stores::channel::tests::message("m1", 10, "Kelp");
    daemon.returns::<methods::ChannelsMessages>(crate::stores::channel::tests::page(
        vec![message],
        false,
    ));
    signs_in(&stores, "Avery", vcx);
    (daemon, stores, vcx)
}

/// What was dropped is released with the next update.
fn released(vcx: &mut VisualTestContext) {
    vcx.update(|_, _| ());
    vcx.run_until_parked();
}

/// Blake has an account of their own; Cleo signs in to Avery's.
fn signs_in(stores: &Stores, who: &str, vcx: &mut VisualTestContext) {
    let first = if who == "Cleo" { "Cleo" } else { "Avery" };
    let accounts = list(vec![
        account("a", first, who != "Blake", true),
        account("b", "Blake", who == "Blake", true),
    ]);
    // Each comes by a sign-in of their own; Avery's is the one of the bench.
    let now = conduit_protocol::AccountList {
        in_charge: if who == "Avery" {
            String::new()
        } else {
            who.into()
        },
        ..accounts
    };
    stores.accounts.update(vcx, |a, cx| a.adopt(now, cx));
    vcx.update(|_, cx| {
        // The chat pane's part.
        let typist = Typist::now(stores.accounts.read(cx), cx);
        held_edits_follow(typist, cx);
        let scope = stores.accounts.read(cx).scope_in_session();
        stores.hermes_rooms.update(cx, |h, _| h.set_account(scope));
    });
    vcx.run_until_parked();
}

/// How many questions are up, each answered with `yes`.
fn answers(yes: bool, vcx: &mut VisualTestContext) -> usize {
    vcx.run_until_parked();
    let asked = vcx.update(|_, cx| std::mem::take(&mut cx.global_mut::<HeldAnswers>().0));
    let count = asked.len();
    for ask in asked {
        let _ = ask.send(yes);
    }
    vcx.run_until_parked();
    count
}

/// Quit, each question answered with `yes`: how many there were, and whether the app went.
fn quits(yes: bool, vcx: &mut VisualTestContext) -> (usize, bool) {
    let went = Rc::new(Cell::new(false));
    let done = went.clone();
    vcx.update(|_, cx| quit_to(Rc::new(move |_| done.set(true)), cx));
    let mut asked = 0;
    for _ in 0..3 {
        asked += answers(yes, vcx);
        vcx.executor().advance_clock(Duration::from_millis(300));
    }
    vcx.run_until_parked();
    (asked, went.get())
}

fn chat(daemon: &FakeDaemon, vcx: &mut VisualTestContext) -> Entity<ChatStore> {
    let rpc = daemon.rpc();
    let store = vcx.new(|cx| ChatStore::new(rpc, Rc::new(|_, _| {}), "c1".into(), cx));
    vcx.run_until_parked();
    store
}

fn question(store: &Entity<ChatStore>, vcx: &mut VisualTestContext) -> Option<String> {
    store.read_with(vcx, |s, _| s.question_edit().map(|q| q.1.to_string()))
}

fn area(stores: &Stores, vcx: &mut VisualTestContext) -> Entity<AreaPane> {
    let temp = crate::temp_dir_kept_for_test();
    let layout = vcx.new(|_| LayoutStore::load(temp.join("layout.json")));
    let s = stores.clone();
    vcx.update(|window, cx| cx.new(|cx| AreaPane::new(s, layout, window, cx)))
}

fn channel(
    stores: &Stores,
    area: &Entity<AreaPane>,
    vcx: &mut VisualTestContext,
) -> Entity<ChannelPane> {
    let item = AreaItem::Channel("c1".into());
    (stores.navigation).update(vcx, |n, cx| n.open_item(item.clone(), cx));
    vcx.run_until_parked();
    vcx.update(|window, cx| area.update(cx, |p, cx| channels::sync(p, Some(&item), window, cx)));
    vcx.run_until_parked();
    area.read_with(vcx, |p, _| p.channel.clone())
        .expect("the channel")
}

fn edits(pane: &Entity<ChannelPane>, text: &str, vcx: &mut VisualTestContext) {
    pane.update(vcx, |p, cx| {
        p.store.update(cx, |s, cx| {
            s.start_editing(Some("m1".into()), false, cx);
            s.edits("m1", text.into());
        })
    });
}

fn edited(pane: &Entity<ChannelPane>, vcx: &mut VisualTestContext) -> Option<String> {
    pane.read_with(vcx, |p, cx| p.store.read(cx).edit_draft.clone())
}

fn room(stores: &Stores, vcx: &mut VisualTestContext) -> Entity<HermesRoomPane> {
    stores.hermes_rooms.update(vcx, |h, cx| {
        h.set_gateway(Some("https://gateway.example#default".into()));
        h.show(Some("r1"), cx)
    });
    let s = stores.clone();
    let pane =
        vcx.update(|window, cx| cx.new(|cx| HermesRoomPane::new(s, "r1".into(), window, cx)));
    vcx.run_until_parked();
    pane
}

fn settings(stores: &Stores, vcx: &mut VisualTestContext) -> Entity<PersonalizationPane> {
    let s = stores.clone();
    let pane = vcx.update(|window, cx| cx.new(|cx| PersonalizationPane::new(s, window, cx)));
    vcx.run_until_parked();
    pane
}

fn types_prompt(pane: &Entity<PersonalizationPane>, text: &str, vcx: &mut VisualTestContext) {
    vcx.update(|window, cx| {
        let field = pane.read(cx).system_prompt.clone();
        field.update(cx, |f, cx| f.set_value(text, window, cx))
    });
    vcx.run_until_parked();
}

fn prompt(pane: &Entity<PersonalizationPane>, vcx: &mut VisualTestContext) -> String {
    pane.read_with(vcx, |p, cx| p.system_prompt.read(cx).value().to_string())
}

fn garden() -> ChannelSummary {
    serde_json::from_value(json!({"id": "c1", "name": "garden", "description": "Seeds"})).unwrap()
}

fn form(
    stores: &Stores,
    channel: Option<ChannelSummary>,
    vcx: &mut VisualTestContext,
) -> Entity<ChannelForm> {
    vcx.update(|window, cx| match channel {
        Some(channel) => form::open_edit(stores.clone(), channel, window, cx),
        None => form::open_new(stores.clone(), window, cx),
    });
    vcx.run_until_parked();
    vcx.update(|_, cx| sheet::current(cx)).expect("the form")
}

fn fills(form: &Entity<ChannelForm>, name: &str, about: &str, vcx: &mut VisualTestContext) {
    form.update_in(vcx, |f, window, cx| {
        f.name.update(cx, |s, cx| s.set_value(name, window, cx));
        (f.description).update(cx, |s, cx| s.set_value(about, window, cx));
    });
}

fn filled(form: &Entity<ChannelForm>, vcx: &mut VisualTestContext) -> [String; 2] {
    form.read_with(vcx, |f, cx| {
        [&f.name, &f.description].map(|f| f.read(cx).value().to_string())
    })
}

fn calendar(stores: &Stores, vcx: &mut VisualTestContext) -> Entity<NewCalendarSheet> {
    vcx.update(|window, cx| new_calendar::open(stores.clone(), window, cx));
    vcx.run_until_parked();
    vcx.update(|_, cx| sheet::current(cx)).expect("the sheet")
}

fn esc<V: SheetBody>(body: &Entity<V>, vcx: &mut VisualTestContext) {
    body.update_in(vcx, |b, window, cx| b.cancel(window, cx));
}

fn is_open(vcx: &mut VisualTestContext) -> bool {
    vcx.run_until_parked();
    vcx.update(|_, cx| sheet::is_open(cx))
}

/// One question for an edit in a chat, one in a channel, a room's box, the system prompt and
/// a sheet. Cancel leaves everything as it is.
#[gpui_kit::test]
fn quit_asks_once_for_all_that_is_typed(cx: &mut TestAppContext) {
    let (daemon, stores, vcx) = start(cx);
    let (store, window) = (chat(&daemon, vcx), area(&stores, vcx));
    let pane = channel(&stores, &window, vcx);
    let (room, prompts) = (room(&stores, vcx), settings(&stores, vcx));
    assert_eq!(quits(true, vcx), (0, true), "nothing typed");

    for text in ["When does it cool?", "When does kiln B cool?"] {
        store.update(vcx, |s, cx| s.set_question_edit("u1", text.into(), cx));
    }
    edits(&pane, "Kelp, all of it", vcx);
    room.update_in(vcx, |p, window, cx| {
        p.type_text("Who waters today?", window, cx)
    });
    types_prompt(&prompts, "Answer in metres", vcx);
    let sheet = calendar(&stores, vcx);
    sheet.update_in(vcx, |s, window, cx| s.set_name("Tides", window, cx));

    assert_eq!(quits(false, vcx), (1, false), "Cancel");
    assert!(is_open(vcx));
    assert_eq!(question(&store, vcx).unwrap(), "When does kiln B cool?");
    assert_eq!(edited(&pane, vcx).unwrap(), "Kelp, all of it");
    assert_eq!(prompt(&prompts, vcx), "Answer in metres");
    assert_eq!(quits(true, vcx), (1, true), "Discard");
}

/// Each of them is enough for the question, and a field that holds what it opened with isn't.
#[gpui_kit::test]
fn quit_asks_about_each_place(cx: &mut TestAppContext) {
    let (daemon, stores, vcx) = start(cx);
    let store = chat(&daemon, vcx);
    let types = |text: &str, vcx: &mut VisualTestContext| {
        store.update(vcx, |s, cx| s.set_question_edit("u1", text.into(), cx));
    };
    types("When does it cool?", vcx);
    assert_eq!(quits(true, vcx), (0, true), "an edit without a change");
    types("When does kiln B cool?", vcx);
    assert_eq!(quits(false, vcx), (1, false), "a question");
    store.update(vcx, |s, cx| s.end_question_edit("u1", cx));
    assert_eq!(quits(true, vcx), (0, true), "cancelled");

    let window = area(&stores, vcx);
    let pane = channel(&stores, &window, vcx);
    edits(&pane, "Kelp, all of it", vcx);
    assert_eq!(quits(false, vcx), (1, false), "a channel's message");
    (pane.read_with(vcx, |p, _| p.store.clone()))
        .update(vcx, |s, cx| s.start_editing(None, false, cx));
    assert_eq!(quits(true, vcx), (0, true), "cancelled");

    let room = room(&stores, vcx);
    for (text, asks) in [("Who waters today?", 1), ("", 0)] {
        room.update_in(vcx, |p, window, cx| p.type_text(text, window, cx));
        assert_eq!(quits(asks == 0, vcx), (asks, asks == 0), "a room: {text}");
    }

    let prompts = settings(&stores, vcx);
    for (text, asks) in [("Answer in metres", 1), ("", 0)] {
        types_prompt(&prompts, text, vcx);
        assert_eq!(
            quits(asks == 0, vcx),
            (asks, asks == 0),
            "the prompt: {text}"
        );
    }

    let sheet = calendar(&stores, vcx);
    sheet.update_in(vcx, |s, window, cx| s.set_name("Tides", window, cx));
    assert_eq!(quits(false, vcx), (1, false), "a calendar");
    esc(&sheet, vcx);
    for (channel, about, asks) in [(None, "", 1), (Some(garden()), "Seeds", 0)] {
        assert!(!is_open(vcx));
        let form = form(&stores, channel, vcx);
        fills(&form, "garden", about, vcx);
        assert_eq!(
            quits(false, vcx),
            (asks, asks == 0),
            "a form with {about:?}"
        );
        if asks > 0 {
            esc(&form, vcx);
        }
    }
}

/// Esc throws a name away, as on any Mac, and asks first about a description.
#[gpui_kit::test]
fn esc_asks_about_a_description_only(cx: &mut TestAppContext) {
    let (_, stores, vcx) = start(cx);
    let sheet = calendar(&stores, vcx);
    sheet.update_in(vcx, |s, window, cx| s.set_name("Tides", window, cx));
    esc(&sheet, vcx);
    assert_eq!((answers(true, vcx), is_open(vcx)), (0, false), "a calendar");

    let named = form(&stores, None, vcx);
    fills(&named, "garden", "", vcx);
    esc(&named, vcx);
    assert_eq!((answers(true, vcx), is_open(vcx)), (0, false), "a name");

    let described = form(&stores, Some(garden()), vcx);
    fills(&described, "garden", "Who brings what", vcx);
    for yes in [false, true] {
        esc(&described, vcx);
        assert_eq!(
            (answers(yes, vcx), is_open(vcx)),
            (1, !yes),
            "a description"
        );
    }
}

/// The account goes by itself: what was typed waits for who typed it. Blake, and Cleo in the
/// same account, don't get it.
#[gpui_kit::test]
fn typed_words_wait_for_who_typed_them(cx: &mut TestAppContext) {
    let (daemon, stores, vcx) = start(cx);
    for other in ["Blake", "Cleo"] {
        let store = chat(&daemon, vcx);
        for text in ["When does it cool?", "When does kiln B cool?"] {
            store.update(vcx, |s, cx| s.set_question_edit("u1", text.into(), cx));
        }
        drop(store);
        let prompts = settings(&stores, vcx);
        types_prompt(&prompts, "Answer in metres", vcx);
        drop(prompts);
        released(vcx);

        signs_in(&stores, other, vcx);
        let store = chat(&daemon, vcx);
        assert_eq!(question(&store, vcx), None, "{other}");
        drop(store);
        let prompts = settings(&stores, vcx);
        assert_eq!(prompt(&prompts, vcx), "", "{other}");
        drop(prompts);
        released(vcx);

        signs_in(&stores, "Avery", vcx);
        let store = chat(&daemon, vcx);
        assert_eq!(question(&store, vcx).unwrap(), "When does kiln B cool?");
        store.update(vcx, |s, cx| s.end_question_edit("u1", cx));
        let prompts = settings(&stores, vcx);
        assert_eq!(prompt(&prompts, vcx), "Answer in metres");
        types_prompt(&prompts, "", vcx);
        drop(prompts);
        released(vcx);
    }

    // A sheet closes with its account.
    let sheet = calendar(&stores, vcx);
    sheet.update_in(vcx, |s, window, cx| s.set_name("Tides", window, cx));
    signs_in(&stores, "Blake", vcx);
    assert!(!is_open(vcx));
    let blakes = form(&stores, None, vcx);
    fills(&blakes, "orchard", "Who prunes what", vcx);
    signs_in(&stores, "Avery", vcx);
    assert!(!is_open(vcx));
    assert_eq!(quits(false, vcx), (1, false), "both wait");
    let averys = form(&stores, None, vcx);
    assert_eq!(filled(&averys, vcx), ["", ""], "Avery's");
    esc(&averys, vcx);
    assert!(!is_open(vcx));
    let sheet = calendar(&stores, vcx);
    let name = sheet.update_in(vcx, |s, _, cx| s.unsaved(cx));
    assert!(name, "Avery's calendar");
    esc(&sheet, vcx);
    signs_in(&stores, "Blake", vcx);
    let blakes = form(&stores, None, vcx);
    assert_eq!(filled(&blakes, vcx), ["orchard", "Who prunes what"]);
}

/// A room's box is its person's too, and goes with an account that is signed out of.
#[gpui_kit::test]
fn a_rooms_words_go_with_their_person(cx: &mut TestAppContext) {
    let (_, stores, vcx) = start(cx);
    let window = area(&stores, vcx);
    let words = |vcx: &mut VisualTestContext| {
        let pane = room(&stores, vcx);
        pane.read_with(vcx, |p, cx| p.text(cx))
    };
    let pane = room(&stores, vcx);
    let writes = |vcx: &mut VisualTestContext| {
        pane.update_in(vcx, |p, window, cx| {
            p.type_text("Who waters today?", window, cx)
        })
    };
    writes(vcx);
    signs_in(&stores, "Blake", vcx);
    assert_eq!(words(vcx), "", "Blake");
    signs_in(&stores, "Avery", vcx);
    assert_eq!(words(vcx), "Who waters today?");
    signs_in(&stores, "Cleo", vcx);
    assert_eq!(words(vcx), "", "Cleo");
    drop(window);
}

/// The next window has the channel's edit again.
#[gpui_kit::test]
fn a_channels_edit_outlasts_the_window(cx: &mut TestAppContext) {
    let (_, stores, vcx) = start(cx);
    for shown in [true, false] {
        let window = area(&stores, vcx);
        let pane = channel(&stores, &window, vcx);
        edits(&pane, "Kelp, all of it", vcx);
        if !shown {
            vcx.update(|window_, cx| {
                window.update(cx, |p, cx| channels::sync(p, None, window_, cx))
            });
        }
        drop((pane, window));
        released(vcx);
        assert_eq!(quits(false, vcx), (1, false), "shown: {shown}");
        let window = area(&stores, vcx);
        let pane = channel(&stores, &window, vcx);
        assert_eq!(
            edited(&pane, vcx).unwrap(),
            "Kelp, all of it",
            "shown: {shown}"
        );
        (pane.read_with(vcx, |p, _| p.store.clone()))
            .update(vcx, |s, cx| s.start_editing(None, false, cx));
    }
}

/// Settings closes: an unsaved prompt is there again, above what the server has by then, and
/// one whose save went through meanwhile is none.
#[gpui_kit::test]
fn the_system_prompt_outlasts_settings(cx: &mut TestAppContext) {
    let (daemon, stores, vcx) = start(cx);
    let has = |prompt: &str| {
        serde_json::from_value::<conduit_protocol::AccountSettingsDto>(
            json!({"systemPrompt": prompt}),
        )
        .unwrap()
    };
    daemon.returns::<methods::SettingsGetAccount>(has("Be brief"));
    let pane = settings(&stores, vcx);
    assert_eq!(prompt(&pane, vcx), "Be brief");
    types_prompt(&pane, "Answer in metres", vcx);
    drop(pane);
    released(vcx);
    assert_eq!(quits(false, vcx), (1, false), "kept");

    let pane = settings(&stores, vcx);
    assert_eq!(prompt(&pane, vcx), "Answer in metres");
    daemon.returns::<methods::SettingsSetAccount>(has("Answer in metres"));
    let save = daemon.hold::<methods::SettingsSetAccount>();
    pane.update(vcx, |p, cx| p.save_system_prompt(cx));
    drop(pane);
    released(vcx);
    daemon.returns::<methods::SettingsGetAccount>(has("Answer in metres"));
    drop(save);
    vcx.run_until_parked();
    assert_eq!(quits(true, vcx), (0, true), "saved");
}

/// Words to a helper that still works are asked about by Quit, and not by Esc.
#[gpui_kit::test]
fn quit_asks_about_words_to_a_helper(cx: &mut TestAppContext) {
    let (daemon, _, vcx) = start(cx);
    let rpc = daemon.rpc();
    let work = vcx.new(|_| HermesWorkStore::new(rpc, "local:hermes_a".into()));
    work.update(vcx, |w, _| {
        w.work = serde_json::from_value(json!({
            "chatId": "local:hermes_a", "loaded": true, "processes": [],
            "subagents": [{"id": "sa-1", "goal": "The north bed", "running": true,
                "acceptingSteer": true}],
        }))
        .ok();
        assert!(w.work.is_some());
    });
    vcx.update(|window, cx| hermes_work_sheet::open(work.clone(), window, cx));
    vcx.run_until_parked();
    let sheet: Entity<BackgroundWorkSheet> = vcx.update(|_, cx| sheet::current(cx)).unwrap();
    sheet.update_in(vcx, |s, window, cx| {
        s.show_subagent(Some("sa-1".into()), window, cx);
        s.writes("Look at the slugs", window, cx);
    });
    assert_eq!(quits(false, vcx), (1, false));
    esc(&sheet, vcx);
    assert_eq!((answers(true, vcx), is_open(vcx)), (0, false));
}

/// Sign Out takes the words along, and asks; a switch leaves them.
#[gpui_kit::test]
fn signing_out_asks_about_typed_words(cx: &mut TestAppContext) {
    let (daemon, stores, vcx) = start(cx);
    let store = chat(&daemon, vcx);
    for text in ["When does it cool?", "When does kiln B cool?"] {
        store.update(vcx, |s, cx| s.set_question_edit("u1", text.into(), cx));
    }
    let loses = |change, vcx: &mut VisualTestContext| {
        vcx.update(|_, cx| kept::lost_by(&stores, &change, cx))
    };
    let (a, b) = ("a".to_string(), "b".to_string());
    assert_eq!(
        loses(
            AccountChange::Switch {
                account_id: b.clone()
            },
            vcx
        ),
        None
    );
    assert_eq!(loses(AccountChange::Remove { account_id: b }, vcx), None);
    let signs_out = AccountChange::Remove {
        account_id: a.clone(),
    };
    assert_eq!(loses(signs_out, vcx), Some(a.clone()));

    // The workspace's alone, as after a switch.
    vcx.update(|_, cx| kept::forget(|id| id == a, cx));
    let signs_out = AccountChange::Remove {
        account_id: a.clone(),
    };
    assert_eq!(loses(signs_out, vcx), Some(a));
}

/// What Sign Out discarded doesn't come back with the account, whether the list that tells of
/// it comes before or after the answer, nor after Sign Out of All.
#[gpui_kit::test]
fn discarded_words_stay_away(cx: &mut TestAppContext) {
    let (daemon, stores, vcx) = start(cx);
    for account in [Some("a"), None] {
        for list_first in [true, false] {
            let what = format!("{account:?}, the list first: {list_first}");
            let store = chat(&daemon, vcx);
            for text in ["When does it cool?", "When does kiln B cool?"] {
                store.update(vcx, |s, cx| s.set_question_edit("u1", text.into(), cx));
            }
            let room = room(&stores, vcx);
            room.update_in(vcx, |p, window, cx| {
                p.type_text("Who waters today?", window, cx)
            });
            let prompts = settings(&stores, vcx);
            types_prompt(&prompts, "Answer in metres", vcx);
            let sheet = calendar(&stores, vcx);
            sheet.update_in(vcx, |s, window, cx| s.set_name("Tides", window, cx));

            if list_first {
                signs_in(&stores, "Blake", vcx);
            }
            vcx.update(|_, cx| unsaved::forget(account, cx));
            if !list_first {
                store.update(vcx, |s, cx| s.hold_edits_for_test(cx));
                signs_in(&stores, "Blake", vcx);
            }
            assert!(!is_open(vcx), "{what}");
            drop((store, room, prompts, sheet));
            released(vcx);
            assert_eq!(quits(true, vcx), (0, true), "{what}");

            signs_in(&stores, "Avery", vcx);
            assert_eq!(question(&chat(&daemon, vcx), vcx), None, "{what}");
            assert_eq!(prompt(&settings(&stores, vcx), vcx), "", "{what}");
            let sheet = calendar(&stores, vcx);
            assert!(!sheet.read_with(vcx, |s, cx| s.unsaved(cx)), "{what}");
            esc(&sheet, vcx);
            released(vcx);
        }
    }
}

/// Settings stays open as somebody else signs in to the same account: nothing of the one
/// before is there to save, also not what is on its way.
#[gpui_kit::test]
fn an_open_prompt_goes_with_its_person(cx: &mut TestAppContext) {
    let (daemon, stores, vcx) = start(cx);
    let pane = settings(&stores, vcx);
    types_prompt(&pane, "Answer in metres", vcx);
    daemon.returns::<methods::SettingsSetAccount>(
        serde_json::from_value(json!({"systemPrompt": "Answer in metres"})).unwrap(),
    );
    let save = daemon.hold::<methods::SettingsSetAccount>();
    pane.update(vcx, |p, cx| p.save_system_prompt(cx));
    types_prompt(&pane, "Answer in yards", vcx);
    daemon.returns::<methods::SettingsGetAccount>(
        serde_json::from_value(json!({"systemPrompt": "Cleo's own"})).unwrap(),
    );
    signs_in(&stores, "Cleo", vcx);
    assert_eq!(prompt(&pane, vcx), "Cleo's own");
    drop(save);
    vcx.run_until_parked();
    assert_eq!(prompt(&pane, vcx), "Cleo's own");
    pane.read_with(vcx, |p, _| assert_eq!(p.prompt_note, None));
    signs_in(&stores, "Avery", vcx);
    assert_eq!(prompt(&pane, vcx), "Answer in yards");
}

/// A sign-in that ends by itself takes the main window along, and the sheet with it. One that
/// was cancelled keeps nothing.
#[gpui_kit::test]
fn a_sheets_words_outlast_its_window(cx: &mut TestAppContext) {
    let (_, stores, vcx) = start(cx);
    for cancelled in [true, false] {
        let sheet = calendar(&stores, vcx);
        sheet.update_in(vcx, |s, window, cx| s.set_name("Tides", window, cx));
        if cancelled {
            esc(&sheet, vcx);
        } else {
            let window = vcx.update(|_, cx| sheet::current_window(cx)).unwrap();
            let _ = window.update(&mut **vcx, |_, window, _| window.remove_window());
        }
        drop(sheet);
        released(vcx);
        assert!(!is_open(vcx));
        let asks = usize::from(!cancelled);
        assert_eq!(quits(cancelled, vcx), (asks, cancelled));
    }
    let sheet = calendar(&stores, vcx);
    assert!(sheet.read_with(vcx, |s, cx| s.unsaved(cx)));
}

/// Nobody gets back to an edit in a chat that was deleted.
#[gpui_kit::test]
fn a_deleted_chats_edit_is_not_asked_about(cx: &mut TestAppContext) {
    let (daemon, _, vcx) = start(cx);
    let store = chat(&daemon, vcx);
    for text in ["When does it cool?", "When does kiln B cool?"] {
        store.update(vcx, |s, cx| s.set_question_edit("u1", text.into(), cx));
    }
    drop(store);
    vcx.update(|_, cx| crate::stores::chat::forget_edits_in(&["c1".into()], cx));
    assert_eq!(quits(true, vcx), (0, true));
}

#[gpui_kit::test]
fn a_libre_chat_account_names_its_person(cx: &mut TestAppContext) {
    let (_, stores, vcx) = start(cx);
    let mut person = |email: &str| {
        let mut list = crate::views::sheet::bench::libre_chat("l1");
        list.libre_chat_accounts = vec![
            serde_json::from_value(json!({
                "id": "l1", "baseUrl": "https://harbour.example", "title": "Harbour",
                "user": {"id": "u", "name": "", "email": email}, "isActive": true,
            }))
            .unwrap(),
        ];
        stores.accounts.update(vcx, |a, cx| a.adopt(list, cx));
        vcx.update(|_, cx| Typist::now(stores.accounts.read(cx), cx))
    };
    let (robin, kit) = (person("robin@example.com"), person("kit@example.com"));
    assert_eq!(robin.scope, kit.scope);
    assert!(robin.is_another(&kit));
}

/// What was sent and refused is the prompts' store's: it is in the field again, and Quit asks
/// about it. What is typed after that is the page's, and stays above it. Neither stands there for the next person.
#[gpui_kit::test]
fn a_refused_prompt_and_what_is_typed_after_it(cx: &mut TestAppContext) {
    let (daemon, stores, vcx) = start(cx);
    daemon.returns::<methods::SettingsGetAccount>(
        serde_json::from_value(json!({"systemPrompt": "Be brief"})).unwrap(),
    );
    let refused = || Err(conduit_daemon::protocol::error("server.error", "no"));
    let pane = settings(&stores, vcx);
    types_prompt(&pane, "Answer in metres", vcx);
    daemon.on::<methods::SettingsSetAccount>(move |_| refused());
    pane.update(vcx, |p, cx| p.save_system_prompt(cx));
    vcx.run_until_parked();
    assert_eq!(prompt(&pane, vcx), "Answer in metres");
    pane.read_with(vcx, |p, _| assert_eq!(p.prompt_note, Some(false)));
    assert_eq!(quits(false, vcx), (1, false), "refused");
    drop(pane);
    released(vcx);
    let pane = settings(&stores, vcx);
    assert_eq!(prompt(&pane, vcx), "Answer in metres", "the store's");

    types_prompt(&pane, "Answer in yards", vcx);
    assert_eq!(quits(false, vcx), (1, false), "typed");
    drop(pane);
    released(vcx);
    let pane = settings(&stores, vcx);
    assert_eq!(prompt(&pane, vcx), "Answer in yards");

    signs_in(&stores, "Cleo", vcx);
    assert_eq!(prompt(&pane, vcx), "Be brief", "an open Settings");
    drop(pane);
    released(vcx);
    let pane = settings(&stores, vcx);
    assert_eq!(prompt(&pane, vcx), "Be brief", "one opened later");
}

/// Settings itself, on `tab`.
fn settings_view(
    stores: &Stores,
    tab: crate::views::settings::Tab,
    vcx: &mut VisualTestContext,
) -> Entity<crate::views::settings::SettingsView> {
    let (s, file) = (
        stores.clone(),
        crate::temp_dir_kept_for_test().join("s.json"),
    );
    let own = vcx.new(|_| crate::stores::settings::SettingsStore::load(file, false, vec![]));
    let view = vcx.update(|window, cx| {
        cx.new(|cx| crate::views::settings::SettingsView::new(own, s, tab, window, cx))
    });
    view.update_in(vcx, |v, window, cx| {
        v.personalization_pane(window, cx);
    });
    vcx.run_until_parked();
    view
}

fn page_of(
    view: &Entity<crate::views::settings::SettingsView>,
    vcx: &mut VisualTestContext,
) -> Entity<PersonalizationPane> {
    view.update_in(vcx, |v, window, cx| v.personalization_pane(window, cx))
}

/// An open Settings starts over for another person in the same account: nothing typed on any
/// page stands there for them, and the first one finds their prompt at once.
#[gpui_kit::test]
fn an_open_settings_starts_over_for_another_person(cx: &mut TestAppContext) {
    use crate::views::settings::Tab;

    let (daemon, stores, vcx) = start(cx);
    daemon.returns::<methods::SettingsGetAccount>(
        serde_json::from_value(json!({"systemPrompt": "Be brief"})).unwrap(),
    );
    let view = settings_view(&stores, Tab::Profile, vcx);
    let page = page_of(&view, vcx);
    types_prompt(&page, "Answer in metres", vcx);
    page.update_in(vcx, |p, window, cx| {
        p.open_editor(None, window, cx);
        (p.memory_input).update(cx, |s, cx| s.set_value("Has a boat", window, cx));
    });
    drop(page);
    signs_in(&stores, "Cleo", vcx);
    view.read_with(vcx, |v, _| {
        assert!(v.personalization.is_none() && v.profile.is_none() && v.chats.is_none());
    });
    let page = page_of(&view, vcx);
    vcx.run_until_parked();
    assert_eq!(prompt(&page, vcx), "Be brief");
    page.read_with(vcx, |p, _| assert!(p.editor.is_none()));
    drop(page);
    signs_in(&stores, "Avery", vcx);
    let page = page_of(&view, vcx);
    vcx.run_until_parked();
    assert_eq!(
        prompt(&page, vcx),
        "Answer in metres",
        "at the first opening"
    );
}

fn named(name: &str, word: &str) -> conduit_protocol::AccountList {
    conduit_protocol::AccountList {
        in_charge: word.into(),
        ..list(vec![account("a", name, true, true)])
    }
}

/// The sign-in `word` came, to a list that says `name`.
fn comes(
    daemon: &FakeDaemon,
    stores: &Stores,
    name: &str,
    word: &str,
    vcx: &mut VisualTestContext,
) {
    use crate::stores::composer::DraftsRead;

    daemon.returns::<methods::AccountsList>(named(name, word));
    (stores.accounts).update(vcx, |a, cx| a.adopt(named(name, word), cx));
    vcx.update(|_, cx| DraftsRead::signed_in("a", word, cx));
    vcx.run_until_parked();
}

/// The account's stored drafts were read in it, and are `kept`.
fn reads(
    daemon: &FakeDaemon,
    name: &str,
    word: &'static str,
    kept: &'static str,
    vcx: &mut VisualTestContext,
) {
    daemon.returns::<methods::AccountsList>(named(name, word));
    let rpc = daemon.rpc();
    vcx.update(|_, cx| unsaved::drafts_read(("a", word, kept), rpc, cx));
    vcx.run_until_parked();
}

/// A channel's edit waits for its person too: not there while a new sign-in has the old name
/// only, there again once it is the same one, and not for another.
#[gpui_kit::test]
fn a_channels_edit_waits_until_its_person_is_known(cx: &mut TestAppContext) {
    for (kept, back) in [("averys", true), ("cleos", false)] {
        let (daemon, stores, vcx) = start(cx);
        reads(&daemon, "Avery", "", "averys", vcx);
        comes(&daemon, &stores, "Avery", "one", vcx);
        reads(&daemon, "Avery", "one", "averys", vcx);
        let window = area(&stores, vcx);
        let pane = channel(&stores, &window, vcx);
        edits(&pane, "Kelp, all of it", vcx);
        drop((pane, window));
        released(vcx);

        comes(&daemon, &stores, "Avery", "two", vcx);
        let window = area(&stores, vcx);
        let pane = channel(&stores, &window, vcx);
        assert_eq!(edited(&pane, vcx), None, "nobody is known");
        reads(&daemon, "Avery", "two", kept, vcx);
        let there = edited(&pane, vcx);
        assert_eq!(there.as_deref(), back.then_some("Kelp, all of it"));
        drop((pane, window));
        released(vcx);
    }
}

fn on_libre_chat(id: &str, is_used: bool) -> conduit_protocol::LibreChatAccountSummary {
    serde_json::from_value(json!({
        "id": id, "baseUrl": "https://harbour.example", "title": "Harbour",
        "user": {"id": id, "name": "", "email": format!("{id}@example.com")},
        "isActive": is_used,
    }))
    .unwrap()
}

/// LibreChat's account `id` has the chats, as conduitd lists that: its ids begin with
/// `librechat:`, and no Open WebUI account is in use, nor active, but one that is being added.
fn beside_open_web_ui(id: &str, adds: bool) -> conduit_protocol::AccountList {
    let mut all = vec![
        account("a", "Avery", false, true),
        account("b", "Blake", false, true),
    ];
    if adds {
        all.push(account("n", "", true, false));
        all[2].user = None;
    }
    let ids = ["librechat:robin", "librechat:kit"];
    conduit_protocol::AccountList {
        primary: conduit_protocol::PrimaryAccount::LibreChat,
        active_libre_chat_account_id: Some(id.into()),
        libre_chat_accounts: ids.map(|one| on_libre_chat(one, one == id)).into(),
        libre_chat_session: conduit_protocol::LibreChatSessionPhase::SignedIn,
        in_charge: format!("{id}, signed in"),
        adding_account: adds,
        ..list(all)
    }
}

/// A LibreChat account has the chats for a while: a channel's edit waits for its person, who
/// is known again only with their account in use.
#[gpui_kit::test]
fn a_channels_edit_waits_while_librechat_has_the_chats(cx: &mut TestAppContext) {
    for (name, kept) in [("Avery", "averys"), ("Cleo", "cleos")] {
        let (daemon, stores, vcx) = start(cx);
        reads(&daemon, "Avery", "", "averys", vcx);
        comes(&daemon, &stores, "Avery", "one", vcx);
        reads(&daemon, "Avery", "one", "averys", vcx);
        let window = area(&stores, vcx);
        let pane = channel(&stores, &window, vcx);
        edits(&pane, "Kelp, all of it", vcx);
        drop(pane);
        for adds in [false, true] {
            let now = beside_open_web_ui("librechat:robin", adds);
            stores.accounts.update(vcx, |a, cx| a.adopt(now, cx));
            vcx.run_until_parked();
            vcx.update(|_, cx| {
                assert!(unsaved::any(Some("a"), cx), "Sign Out of it asks");
                assert!(!unsaved::any(Some("librechat:robin"), cx));
            });
        }
        drop(window);
        released(vcx);
        comes(&daemon, &stores, name, "two", vcx);
        reads(&daemon, name, "two", kept, vcx);
        let window = area(&stores, vcx);
        let pane = channel(&stores, &window, vcx);
        assert_eq!(edited(&pane, vcx).is_some(), name == "Avery", "{name}");
        drop((pane, window));
        released(vcx);
    }
}

/// Without an Open WebUI account in use, what is typed in its sheets is nobody's in
/// particular: it isn't kept for the next one, and Quit asks while it is there.
#[gpui_kit::test]
fn words_without_an_account_arent_kept(cx: &mut TestAppContext) {
    let (_, stores, vcx) = start(cx);
    let uses = |id: &str, vcx: &mut VisualTestContext| {
        let now = beside_open_web_ui(id, false);
        stores.accounts.update(vcx, |a, cx| a.adopt(now, cx));
        vcx.run_until_parked();
    };
    uses("librechat:robin", vcx);
    let sheet = calendar(&stores, vcx);
    sheet.update_in(vcx, |s, window, cx| s.set_name("Tides", window, cx));
    drop(sheet);
    assert_eq!(quits(false, vcx), (1, false));
    uses("librechat:kit", vcx);
    assert!(!is_open(vcx));
    let sheet = calendar(&stores, vcx);
    assert!(!sheet.read_with(vcx, |s, cx| s.unsaved(cx)), "Kit's");
    esc(&sheet, vcx);
    drop(sheet);
    released(vcx);
    assert_eq!(quits(true, vcx), (0, true), "nothing that can't be seen");
}

/// An edit typed back to what the message says is nothing unsaved, also in a channel that
/// isn't shown.
#[gpui_kit::test]
fn an_edit_typed_back_isnt_asked_about(cx: &mut TestAppContext) {
    let (_, stores, vcx) = start(cx);
    let window = area(&stores, vcx);
    for (text, asks) in [("Kelp, all of it", 1), ("Kelp", 0)] {
        let pane = channel(&stores, &window, vcx);
        edits(&pane, text, vcx);
        drop(pane);
        assert_eq!(quits(false, vcx).0, asks, "shown: {text}");
        vcx.update(|w, cx| window.update(cx, |p, cx| channels::sync(p, None, w, cx)));
        vcx.run_until_parked();
        assert_eq!(quits(false, vcx).0, asks, "not shown: {text}");
    }
}

/// Two people have a LibreChat account each, and use the same Hermes: a room's words are of
/// the one who typed them.
#[gpui_kit::test]
fn a_rooms_words_are_of_the_librechat_account(cx: &mut TestAppContext) {
    let (_, stores, vcx) = start(cx);
    vcx.update(|_, cx| crate::stores::hermes_rooms::wire(&stores, cx));
    let window = area(&stores, vcx);
    let uses = |id: &str, vcx: &mut VisualTestContext| {
        let list = beside_open_web_ui(id, false);
        stores.accounts.update(vcx, |a, cx| a.adopt(list, cx));
        vcx.run_until_parked();
        room(&stores, vcx)
    };
    let text = |pane: &Entity<HermesRoomPane>, vcx: &mut VisualTestContext| {
        pane.read_with(vcx, |p, cx| p.text(cx))
    };
    let robins = uses("librechat:robin", vcx);
    robins.update_in(vcx, |p, window, cx| {
        p.type_text("Who waters today?", window, cx)
    });
    drop(robins);
    let kits = uses("librechat:kit", vcx);
    assert_eq!(text(&kits, vcx), "");
    drop(kits);
    let robins = uses("librechat:robin", vcx);
    assert_eq!(text(&robins, vcx), "Who waters today?");
    drop(robins);
    vcx.update(|_, cx| {
        assert!(!unsaved::any(Some("librechat:kit"), cx));
        unsaved::forget(Some("librechat:kit"), cx);
        assert!(unsaved::any(Some("librechat:robin"), cx), "Sign Out asks");
        unsaved::forget(Some("librechat:robin"), cx);
        assert!(!unsaved::any(None, cx), "and takes them along");
    });
    drop(window);
}

/// A sheet opened by somebody not known yet, who is known as it goes: its words are theirs.
#[gpui_kit::test]
fn a_sheets_words_are_of_who_is_known_by_then(cx: &mut TestAppContext) {
    let (_, stores, vcx) = start(cx);
    let now = |name: &str, word: &str, is_used: bool, vcx: &mut VisualTestContext| {
        let now = conduit_protocol::AccountList {
            in_charge: word.into(),
            ..list(vec![
                account("a", name, is_used, true),
                account("b", "Blake", !is_used, true),
            ])
        };
        stores.accounts.update(vcx, |a, cx| a.adopt(now, cx));
        vcx.run_until_parked();
    };
    now("Avery", "one", true, vcx);
    let sheet = calendar(&stores, vcx);
    sheet.update_in(vcx, |s, window, cx| s.set_name("Tides", window, cx));
    drop(sheet);
    now("Cleo", "one", true, vcx);
    now("Cleo", "blakes", false, vcx);
    assert!(!is_open(vcx));
    now("Cleo", "one", true, vcx);
    let sheet = calendar(&stores, vcx);
    assert!(sheet.read_with(vcx, |s, cx| s.unsaved(cx)));
    esc(&sheet, vcx);
    drop(sheet);
    released(vcx);
    assert_eq!(quits(true, vcx), (0, true), "and nobody else's wait");
}

/// A new sign-in whose list has no name for it is nobody known, and not the last person.
#[gpui_kit::test]
fn a_sign_in_without_a_name_is_nobody_known(cx: &mut TestAppContext) {
    let (_, stores, vcx) = start(cx);
    let page = settings(&stores, vcx);
    types_prompt(&page, "Answer in metres", vcx);
    let mut nameless = named("Avery", "two");
    nameless.accounts[0].user = None;
    stores.accounts.update(vcx, |a, cx| a.adopt(nameless, cx));
    vcx.run_until_parked();
    assert_eq!(prompt(&page, vcx), "");
}

/// A new sign-in under the name there was: nobody is known until the account's drafts were
/// read. Of the same person they give everything back; of another, nothing, and a name
/// counts once it is a new one.
#[gpui_kit::test]
fn a_sign_in_under_the_old_name_waits_for_its_drafts(cx: &mut TestAppContext) {
    let (daemon, stores, vcx) = start(cx);
    let typist =
        |vcx: &mut VisualTestContext| vcx.update(|_, cx| Typist::now(stores.accounts.read(cx), cx));
    // In the sign-in there is at the start, or nothing tells who comes next.
    reads(&daemon, "Avery", "", "averys", vcx);
    comes(&daemon, &stores, "Avery", "one", vcx);
    reads(&daemon, "Avery", "one", "averys", vcx);
    let avery = typist(vcx);
    assert!(avery.person.is_some());
    let view = settings_view(&stores, crate::views::settings::Tab::Profile, vcx);
    let page = page_of(&view, vcx);
    types_prompt(&page, "Answer in metres", vcx);
    drop(page);

    // The same person, not known at first.
    comes(&daemon, &stores, "Avery", "two", vcx);
    assert_eq!(typist(vcx).person, None);
    let page = page_of(&view, vcx);
    vcx.run_until_parked();
    assert_eq!(prompt(&page, vcx), "", "nobody's yet");
    reads(&daemon, "Avery", "two", "averys", vcx);
    assert_eq!(typist(vcx), avery);
    assert_eq!(prompt(&page, vcx), "Answer in metres", "looked for again");
    drop(page);

    // Another one, under the name there was, and then under their own.
    comes(&daemon, &stores, "Avery", "three", vcx);
    reads(&daemon, "Avery", "three", "cleos", vcx);
    assert_eq!(typist(vcx).person, None);
    let page = page_of(&view, vcx);
    vcx.run_until_parked();
    assert_eq!(prompt(&page, vcx), "");
    comes(&daemon, &stores, "Cleo", "three", vcx);
    assert!(typist(vcx).person.is_some_and(|p| Some(p) != avery.person));
    assert_eq!(prompt(&page, vcx), "");
}

/// What somebody typed who isn't known is theirs as soon as they are, also after another
/// account was used. Whoever comes by another sign-in is somebody else, known at once or not.
#[gpui_kit::test]
fn an_unknown_persons_words_stay_with_their_sign_in(cx: &mut TestAppContext) {
    let (daemon, stores, vcx) = start(cx);
    // No drafts were read at the start: nothing tells who comes next under the old name.
    let comes = |name: &str, word: &str, is_used: bool, vcx: &mut VisualTestContext| {
        let now = conduit_protocol::AccountList {
            in_charge: word.into(),
            ..list(vec![
                account("a", name, is_used, true),
                account("b", "Blake", !is_used, true),
            ])
        };
        stores.accounts.update(vcx, |a, cx| a.adopt(now, cx));
        let typist = vcx.update(|_, cx| {
            let typist = Typist::now(stores.accounts.read(cx), cx);
            held_edits_follow(typist.clone(), cx);
            typist
        });
        vcx.run_until_parked();
        typist.person.is_some()
    };
    let edits = |vcx: &mut VisualTestContext| {
        let store = chat(&daemon, vcx);
        for text in ["When does it cool?", "When does kiln B cool?"] {
            store.update(vcx, |s, cx| s.set_question_edit("u1", text.into(), cx));
        }
    };
    let edit = |vcx: &mut VisualTestContext| question(&chat(&daemon, vcx), vcx);

    assert!(!comes("Avery", "one", true, vcx));
    let page = settings(&stores, vcx);
    types_prompt(&page, "Answer in metres", vcx);
    edits(vcx);
    drop(page);
    released(vcx);
    assert!(comes("Avery", "blakes", false, vcx));
    assert_eq!(edit(vcx), None, "Blake's");
    assert!(comes("Cleo", "one", true, vcx));
    let page = settings(&stores, vcx);
    assert_eq!(prompt(&page, vcx), "Answer in metres", "Cleo it was");
    assert_eq!(edit(vcx).unwrap(), "When does kiln B cool?");
    drop(page);
    released(vcx);

    // Nobody knows who typed this, and Robin comes by a sign-in of their own.
    assert!(!comes("Cleo", "two", true, vcx));
    let page = settings(&stores, vcx);
    assert_eq!(prompt(&page, vcx), "");
    assert_eq!(edit(vcx), None);
    types_prompt(&page, "Answer in yards", vcx);
    edits(vcx);
    assert!(comes("Robin", "three", true, vcx));
    assert_eq!(prompt(&page, vcx), "", "an open page");
    assert_eq!(edit(vcx), None);
    drop(page);
    released(vcx);
    assert_eq!(quits(true, vcx), (0, true), "nobody can get them back");
}

/// Quit asks about what the server refused, and about what is typed on other pages of an
/// open Settings. What is on its way isn't asked about.
#[gpui_kit::test]
fn quit_asks_about_refused_words_and_open_pages(cx: &mut TestAppContext) {
    use crate::stores::prompts::PromptOf;
    use conduit_protocol::ProfileEdit;

    let (daemon, stores, vcx) = start(cx);
    let refused = || conduit_daemon::protocol::error("server.error", "no");
    let held = daemon.hold::<methods::SettingsSetModelPrompt>();
    daemon.on::<methods::SettingsSetModelPrompt>(move |_| Err(refused()));
    daemon.on::<methods::ProfileUpdate>(move |_| Err(refused()));
    let of = PromptOf::Model("m".into());
    stores.prompts.update(vcx, |p, cx| {
        p.save(of.clone(), "m".into(), "Be curt".into(), cx)
    });
    assert_eq!(quits(true, vcx), (0, true), "on its way");
    held.release();
    vcx.run_until_parked();
    assert_eq!(quits(false, vcx), (1, false), "a refused prompt");
    vcx.update(|_, cx| {
        assert!(!unsaved::any(Some("b"), cx), "not Blake's");
        unsaved::forget(Some("b"), cx);
        assert!(unsaved::any(Some("a"), cx), "Blake's Sign Out leaves it");
        unsaved::forget(Some("a"), cx);
        assert!(!unsaved::any(None, cx));
    });

    let asked = [Some("Wren".to_string()), None, None, None];
    let edit = ProfileEdit::default();
    stores
        .profile
        .update(vcx, |p, cx| p.save(edit, asked, None, cx));
    vcx.run_until_parked();
    assert_eq!(quits(false, vcx), (1, false), "a refused name");
    stores.profile.update(vcx, |p, _| p.let_go(0));
    assert_eq!(quits(true, vcx), (0, true));

    let page = settings(&stores, vcx);
    page.update_in(vcx, |p, window, cx| p.open_editor(None, window, cx));
    assert_eq!(quits(true, vcx), (0, true), "an empty editor");
    page.update_in(vcx, |p, window, cx| {
        (p.memory_input).update(cx, |s, cx| s.set_value("Has a boat", window, cx));
    });
    assert_eq!(quits(false, vcx), (1, false), "a memory");
}

/// The session ends with a sheet down: AppKit would only hide it, for the next person.
/// It goes before the main window does, with its words put by; one without any goes too.
#[gpui_kit::test]
fn a_sheet_goes_before_the_main_window(cx: &mut TestAppContext) {
    let (_, stores, vcx) = start(cx);
    for name in ["Tides", ""] {
        let sheet = calendar(&stores, vcx);
        sheet.update_in(vcx, |s, window, cx| s.set_name(name, window, cx));
        drop(sheet);
        let window = vcx.update(|_, cx| sheet::current_window(cx)).unwrap();
        let main = vcx.update(|window, _| window.window_handle());
        let went = Rc::new(Cell::new(false));
        let goes = went.clone();
        vcx.update(|_, cx| {
            sheet::goes_before(main, cx, move |cx| {
                assert!(window.update(cx, |_, _, _| ()).is_err(), "the sheet first");
                goes.set(true);
            })
        });
        vcx.run_until_parked();
        assert!(went.get() && !is_open(vcx), "{name:?}");
        signs_in(&stores, "Cleo", vcx);
        let cleos = calendar(&stores, vcx);
        assert!(!cleos.read_with(vcx, |s, cx| s.unsaved(cx)), "{name:?}");
        esc(&cleos, vcx);
        signs_in(&stores, "Avery", vcx);
        let averys = calendar(&stores, vcx);
        let has = averys.read_with(vcx, |s, cx| s.unsaved(cx));
        assert_eq!(has, !name.is_empty(), "{name:?}");
        esc(&averys, vcx);
    }
}

/// The page that says the app and its background process don't match.
struct VersionsPage(Stores);

impl Render for VersionsPage {
    fn render(&mut self, _: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
        let status = crate::stores::connection::Status::VersionMismatch {
            daemon: "2".into(),
            app: "3".into(),
        };
        crate::views::status::status_screen(&status, &self.0.connection, cx)
    }
}

/// Its Quit asks as any other does.
#[gpui_kit::test]
fn quit_on_the_versions_page_asks_too(cx: &mut TestAppContext) {
    let (daemon, stores, vcx) = start(cx);
    vcx.update(|window, cx| {
        window.replace_root(cx, |_, _| VersionsPage(stores.clone()));
    });
    vcx.run_until_parked();
    let presses = |vcx: &mut VisualTestContext| {
        let button = vcx.debug_bounds("status-quit-button").expect("drawn");
        vcx.simulate_click(button.center(), Modifiers::none());
        answers(false, vcx)
    };
    assert_eq!(presses(vcx), 0, "nothing typed");
    let store = chat(&daemon, vcx);
    for text in ["When does it cool?", "When does kiln B cool?"] {
        store.update(vcx, |s, cx| s.set_question_edit("u1", text.into(), cx));
    }
    assert_eq!(presses(vcx), 1);
    assert!(question(&store, vcx).is_some(), "Cancel");
}

/// A save that never lands, as with the background process gone, holds Quit up for its
/// three seconds and no longer.
#[gpui_kit::test]
fn quit_never_hangs_on_a_save(cx: &mut TestAppContext) {
    let (_, _stores, vcx) = start(cx);
    let went = Rc::new(Cell::new(false));
    let done = went.clone();
    vcx.update(|_, cx| {
        sheet::save_before_quit(cx, |_| Some(Box::pin(futures::future::pending())));
        quit_to(Rc::new(move |_| done.set(true)), cx);
    });
    for (wait, goes) in [(2900, false), (200, true)] {
        vcx.executor().advance_clock(Duration::from_millis(wait));
        vcx.run_until_parked();
        assert_eq!(went.get(), goes, "after {wait} ms more");
    }
}

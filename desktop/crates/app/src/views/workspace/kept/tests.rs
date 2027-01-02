use std::cell::Cell;
use std::rc::Rc;

use conduit_protocol::{
    AccountChangeOutcome, AccountChangeResult, AccountList, WorkspaceKind, methods,
};
use futures::FutureExt as _;
use gpui_kit::{AppContext as _, Entity, TestAppContext, VisualTestContext};
use serde_json::{Value, json};

use super::super::editor::bench::{detail, manages_all};
use super::*;
use crate::shell::sheet::HeldAnswers;
use crate::stores::accounts::tests::{account, list};
use crate::stores::composer::DraftsRead;
use crate::stores::navigation::WorkspaceSection::*;
use crate::stores::rpc::fake::FakeDaemon;
use crate::views::accounts::{
    change_account, change_account_then, sign_out_active, signed_out_of_all,
};
use crate::views::sheet::bench::bench;

const EDITORS: [(WorkspaceSection, WorkspaceKind, &str); 5] = [
    (Models, WorkspaceKind::Models, "system"),
    (Knowledge, WorkspaceKind::Knowledge, "description"),
    (Prompts, WorkspaceKind::Prompts, "content"),
    (Tools, WorkspaceKind::Tools, "code"),
    (Skills, WorkspaceKind::Skills, "content"),
];

fn item(kind: WorkspaceKind) -> conduit_protocol::WorkspaceDetail {
    let item: Value = match kind {
        WorkspaceKind::Models => json!({"id": "i", "name": "Tides", "baseModelId": "base"}),
        WorkspaceKind::Prompts => json!({"id": "i", "name": "Tides", "command": "tides",
            "content": "As saved"}),
        WorkspaceKind::Knowledge => json!({"id": "i", "name": "Tides"}),
        _ => json!({"id": "i", "name": "Tides", "content": "As saved"}),
    };
    detail(kind, item)
}

fn workspace(cx: &mut TestAppContext) -> (FakeDaemon, Stores, &mut VisualTestContext) {
    let (daemon, stores, vcx) = bench(cx);
    daemon.returns::<methods::WorkspaceCapabilities>(manages_all());
    daemon.on::<methods::WorkspaceGet>(|asked| {
        let kind = serde_json::from_value(asked["kind"].clone()).expect("a kind");
        Ok(serde_json::to_value(item(kind)).expect("an item"))
    });
    signed_in(&stores, [true, false], vcx);
    vcx.update(|_, cx| cx.set_global(HeldAnswers::default()));
    (daemon, stores, vcx)
}

/// Avery's account and Blake's, and which of them is in use.
fn accounts([avery, blake]: [bool; 2]) -> AccountList {
    list(vec![
        account("a", "Avery", avery, true),
        account("b", "Blake", blake, true),
    ])
}

fn signed_in(stores: &Stores, which: [bool; 2], vcx: &mut VisualTestContext) {
    (stores.accounts).update(vcx, |a, cx| a.adopt(accounts(which), cx));
    vcx.run_until_parked();
    let list = stores.accounts.read_with(vcx, |a, _| a.list.clone());
    assert_eq!(list, Some(accounts(which)), "the daemon says another one");
}

/// The workspace as the main window opens it.
fn opens(stores: &Stores, vcx: &mut VisualTestContext) -> Entity<WorkspacePane> {
    let stores = stores.clone();
    let pane =
        vcx.update(|window, cx| cx.new(|cx| WorkspacePane::new(stores, Prompts, window, cx)));
    vcx.run_until_parked();
    pane
}

fn types(
    pane: &Entity<WorkspacePane>,
    (section, _, field): (WorkspaceSection, WorkspaceKind, &str),
    id: Option<&str>,
    words: &str,
    vcx: &mut VisualTestContext,
) {
    let id = id.map(String::from);
    vcx.update(|window, cx| pane.update(cx, |p, cx| p.open_now(section, id, window, cx)));
    vcx.run_until_parked();
    let editor = pane.read_with(vcx, |p, _| p.editors[&section].clone());
    vcx.update(|window, cx| match editor {
        EditorView::Model(e) => e.update(cx, |e, cx| e.set_field(field, words, window, cx)),
        EditorView::Knowledge(e) => e.update(cx, |e, cx| e.set_field(field, words, window, cx)),
        EditorView::Prompt(e) => e.update(cx, |e, cx| e.set_field(field, words, window, cx)),
        EditorView::Tool(e) => e.update(cx, |e, cx| e.set_field(field, words, window, cx)),
        EditorView::Skill(e) => e.update(cx, |e, cx| e.set_field(field, words, window, cx)),
    });
    vcx.run_until_parked();
}

/// What the editor of `section` has that isn't saved, and of which item.
fn typed(
    pane: &Entity<WorkspacePane>,
    section: WorkspaceSection,
    vcx: &mut VisualTestContext,
) -> Option<(Option<String>, String)> {
    pane.read_with(vcx, |p, cx| {
        let editor = p.editors.get(&section)?;
        let words = match Edits::of(editor, cx)? {
            Edits::Model(e) => e.words(),
            Edits::Knowledge(e) => e.words(),
            Edits::Prompt(e) => e.words(),
            Edits::Tool(e) => e.words(),
            Edits::Skill(e) => e.words(),
        };
        Some((editor.item_id(cx), words))
    })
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

/// Every editor has its edits again once the window is, or the account, whatever they are
/// of; and they can go back to what was saved.
#[gpui_kit::test]
fn edits_outlast_the_window_and_the_account(cx: &mut TestAppContext) {
    let (_, stores, vcx) = workspace(cx);
    for window_closes in [true, false] {
        for id in [Some("i"), None] {
            let mut pane = opens(&stores, vcx);
            for editor in EDITORS {
                // A base is made in a sheet of its own.
                if id.is_some() || editor.0 != Knowledge {
                    types(&pane, editor, id, "High at six", vcx);
                }
            }
            if window_closes {
                drop(pane);
                vcx.run_until_parked();
                pane = opens(&stores, vcx);
            } else {
                signed_in(&stores, [false, true], vcx);
                for (section, ..) in EDITORS {
                    assert_eq!(typed(&pane, section, vcx), None, "{section:?}: Blake's");
                }
                signed_in(&stores, [true, false], vcx);
            }
            let what = format!("window closes: {window_closes}, item {id:?}");
            for (section, ..) in EDITORS {
                let has = (id.is_some() || section != Knowledge)
                    .then(|| (id.map(String::from), "High at six".to_string()));
                assert_eq!(typed(&pane, section, vcx), has, "{section:?}, {what}");
            }
            vcx.update(|_, cx| pane.update(cx, |p, _| p.editors.clear()));
        }
    }
    assert_eq!(answers(true, vcx), 0, "nothing was asked");
}

/// The app holds the page of a closed window until the next one is made.
#[gpui_kit::test]
fn edits_are_in_the_next_window(cx: &mut TestAppContext) {
    let (_, stores, vcx) = workspace(cx);
    let held = opens(&stores, vcx);
    types(&held, EDITORS[2], Some("i"), "High at six", vcx);
    let next = vcx.update(|window, cx| {
        let next = cx.new(|cx| WorkspacePane::new(stores.clone(), Prompts, window, cx));
        drop(held);
        next
    });
    vcx.run_until_parked();
    let there = (Some("i".to_string()), "High at six".to_string());
    assert_eq!(typed(&next, Prompts, vcx), Some(there));
}

/// Another person who signs in to the same account doesn't get them.
#[gpui_kit::test]
fn another_user_of_the_account_gets_no_edits(cx: &mut TestAppContext) {
    let (_, stores, vcx) = workspace(cx);
    let pane = opens(&stores, vcx);
    types(&pane, EDITORS[2], Some("i"), "High at six", vcx);
    let cleo = list(vec![account("a", "Cleo", true, true)]);
    (stores.accounts).update(vcx, |a, cx| a.adopt(cleo, cx));
    vcx.run_until_parked();
    assert_eq!(typed(&pane, Prompts, vcx), None);
    signed_in(&stores, [true, false], vcx);
    assert!(typed(&pane, Prompts, vcx).is_some(), "Avery's again");
}

/// Quit asks once for all editors, and for those whose window is closed.
#[gpui_kit::test]
fn quit_asks_once_about_edits(cx: &mut TestAppContext) {
    let (_, stores, vcx) = workspace(cx);
    let went = Rc::new(Cell::new(0));
    let quits = |vcx: &mut VisualTestContext| {
        let went = went.clone();
        vcx.update(|_, cx| quit_with(cx, move |_| went.set(went.get() + 1)));
    };
    quits(vcx);
    assert_eq!((answers(true, vcx), went.take()), (0, 1), "nothing typed");

    let pane = opens(&stores, vcx);
    types(&pane, EDITORS[2], Some("i"), "High at six", vcx);
    types(&pane, EDITORS[3], None, "def tide(): ...", vcx);
    quits(vcx);
    vcx.run_until_parked();
    quits(vcx);
    assert_eq!((answers(false, vcx), went.take()), (1, 0), "Cancel");
    assert!(typed(&pane, Prompts, vcx).is_some() && typed(&pane, Tools, vcx).is_some());
    // Blake's in use: Avery's wait.
    signed_in(&stores, [false, true], vcx);
    quits(vcx);
    assert_eq!((answers(true, vcx), went.take()), (1, 1), "Discard");
}

/// Quit asks where somebody sees it, whatever became of the windows the app had: closed
/// by hand, with the sign-in that ended, or never opened.
#[gpui_kit::test]
fn quit_asks_in_a_window_that_is_there(cx: &mut TestAppContext) {
    let (_, stores, vcx) = workspace(cx);
    vcx.update(|_, cx| {
        crate::install_state_for_test(stores.clone(), cx);
        let layout = cx.global::<AppState>().layout.clone();
        layout.update(cx, |l, cx| l.set_last_main(false, cx));
    });
    let pane = opens(&stores, vcx);
    types(&pane, EDITORS[2], Some("i"), "High at six", vcx);
    drop(pane);
    vcx.run_until_parked();

    let closes = |handle: AnyWindowHandle, cx: &mut App| {
        let _ = handle.update(cx, |_, window, _| window.remove_window());
    };
    for (what, main_was, setup_was) in [
        ("no window was opened", false, false),
        ("the sign-in's was closed", false, true),
        ("the main one was closed", true, false),
        ("both were closed", true, true),
    ] {
        vcx.update(|_, cx| {
            crate::windows::open_setup(cx);
            let (setup, _) = cx.global::<AppState>().setup_window.clone().expect("open");
            cx.defer(move |cx| closes(setup, cx));
            let state = cx.global_mut::<AppState>();
            state.main_window = main_was.then_some(setup);
            if !setup_was {
                state.setup_window = None;
            }
        });
        vcx.run_until_parked();
        for (yes, goes) in [(false, 0), (true, 1)] {
            let went = Rc::new(Cell::new(0));
            let counts = went.clone();
            vcx.cx
                .update(|cx| quit_with(cx, move |_| counts.set(counts.get() + 1)));
            assert_eq!(answers(yes, vcx), 1, "{what}");
            assert_eq!(went.get(), goes, "{what}");
        }
        let front = vcx.cx.update(crate::windows::front_window);
        vcx.cx
            .update(|cx| closes(front.expect("it was asked in"), cx));
        vcx.run_until_parked();
    }
}

/// The person is known only once the rights are: what was kept comes back then.
#[gpui_kit::test]
fn edits_come_back_once_their_user_is_known(cx: &mut TestAppContext) {
    let (_, stores, vcx) = workspace(cx);
    let mut pane = opens(&stores, vcx);
    types(&pane, EDITORS[2], Some("i"), "High at six", vcx);
    drop(pane);
    vcx.run_until_parked();
    let mut unknown = accounts([true, false]);
    unknown.accounts[0].user = None;
    (stores.accounts).update(vcx, |a, cx| a.adopt(unknown, cx));
    pane = opens(&stores, vcx);
    assert_eq!(typed(&pane, Prompts, vcx), None);
    signed_in(&stores, [true, false], vcx);
    assert!(typed(&pane, Prompts, vcx).is_some());
}

/// What was typed before it was known whose the account is waits for that, also with the
/// window closed meanwhile; and goes where another sign-in came first, as nobody can tell
/// then whose it was.
#[gpui_kit::test]
fn edits_typed_before_their_user_is_known_are_theirs(cx: &mut TestAppContext) {
    for another_comes in [false, true] {
        let (daemon, stores, vcx) = workspace(cx);
        let signs_in = |word: &str, vcx: &mut VisualTestContext| {
            let now = AccountList {
                in_charge: word.into(),
                ..accounts([true, false])
            };
            daemon.returns::<methods::AccountsList>(now.clone());
            stores.accounts.update(vcx, |a, cx| a.adopt(now, cx));
            vcx.update(|_, cx| DraftsRead::signed_in("a", word, cx));
            vcx.run_until_parked();
        };
        let reads = |word: &'static str, vcx: &mut VisualTestContext| {
            let rpc = daemon.rpc();
            vcx.update(|_, cx| unsaved::drafts_read(("a", word, "averys"), rpc, cx));
            vcx.run_until_parked();
        };
        // In the sign-in there is at the start too, or nothing tells who comes next.
        signs_in("", vcx);
        reads("", vcx);
        signs_in("one", vcx);
        reads("one", vcx);
        // Under the same name, which can be the last one's still.
        signs_in("two", vcx);
        let pane = opens(&stores, vcx);
        types(&pane, EDITORS[2], Some("i"), "High at six", vcx);
        let whose = pane.read_with(vcx, |p, _| p.whose.clone());
        assert_eq!(whose.and_then(|whose| whose.person), None);
        drop(pane);
        // A dropped view is released with the next update.
        vcx.update(|_, _| ());
        vcx.run_until_parked();
        assert!(vcx.update(|_, cx| has_edits(None, cx)), "they wait");
        if another_comes {
            signs_in("three", vcx);
            reads("three", vcx);
        } else {
            reads("two", vcx);
        }
        let pane = opens(&stores, vcx);
        assert_eq!(
            typed(&pane, Prompts, vcx).is_some(),
            !another_comes,
            "another comes: {another_comes}"
        );
        // Or they are kept, and there for the next round.
        vcx.update(|_, cx| pane.update(cx, |p, _| p.editors.clear()));
        drop(pane);
    }
}

/// Switch and Sign Out ask first. Cancel changes nothing, and a change that was refused
/// takes no edits along.
#[gpui_kit::test]
fn leaving_the_account_asks_about_its_edits(cx: &mut TestAppContext) {
    let (daemon, stores, vcx) = workspace(cx);
    let switch = AccountChange::Switch {
        account_id: "b".into(),
    };
    let result = |outcome, which| AccountChangeResult {
        outcome,
        accounts: accounts(which),
        leaving: None,
    };
    let pane = opens(&stores, vcx);
    let leaves = |change: &AccountChange, vcx: &mut VisualTestContext| {
        vcx.update(|window, cx| change_account(&stores, change.clone(), window, cx));
    };
    let sent = || {
        daemon.calls::<methods::AccountsSwitch>().len()
            + daemon.calls::<methods::AccountsRemove>().len()
    };
    types(&pane, EDITORS[2], Some("i"), "High at six", vcx);
    let remove = AccountChange::Remove {
        account_id: "a".into(),
    };
    for change in [&switch, &remove] {
        leaves(change, vcx);
        assert_eq!((answers(false, vcx), sent()), (1, 0), "{change:?}: Cancel");
        assert!(typed(&pane, Prompts, vcx).is_some(), "{change:?}: Cancel");
    }

    daemon.once::<methods::AccountsSwitch>(Ok(result(
        AccountChangeOutcome::Unchanged,
        [true, false],
    )));
    leaves(&switch, vcx);
    assert_eq!((answers(true, vcx), sent()), (1, 1));
    signed_in(&stores, [false, true], vcx);
    signed_in(&stores, [true, false], vcx);
    assert!(typed(&pane, Prompts, vcx).is_some(), "it wasn't left");

    daemon.once::<methods::AccountsSwitch>(Ok(result(AccountChangeOutcome::Done, [false, true])));
    leaves(&switch, vcx);
    assert_eq!((answers(true, vcx), sent()), (1, 2));
    signed_in(&stores, [true, false], vcx);
    assert_eq!(typed(&pane, Prompts, vcx), None, "discarded");
    assert!(!vcx.update(|_, cx| has_edits(None, cx)));
}

/// When the accounts are read again and name the next one: the app hears it beside the
/// answer to the change, before or after.
#[derive(Clone, Copy, Debug, PartialEq)]
enum News {
    Before,
    With,
    After,
}

/// What was discarded stays away once its account is there again, whenever the change was
/// heard of.
#[gpui_kit::test]
fn discarded_edits_stay_away_whenever_the_change_is_heard_of(cx: &mut TestAppContext) {
    let (daemon, stores, vcx) = workspace(cx);
    daemon.on::<methods::AccountsKeptOnlyHere>(|_| Ok(json!({"chats": false, "notes": false})));
    let switch = AccountChange::Switch {
        account_id: "b".into(),
    };
    let next = accounts([false, true]);
    for outcome in [
        AccountChangeOutcome::Done,
        AccountChangeOutcome::NeedsSignIn,
    ] {
        for signs_out in [false, true] {
            for news in [News::Before, News::With, News::After] {
                let what = format!("{outcome:?}, signs out: {signs_out}, {news:?}");
                let pane = opens(&stores, vcx);
                types(&pane, EDITORS[2], Some("i"), "High at six", vcx);
                types(&pane, EDITORS[3], None, "def tide(): ...", vcx);
                let result = AccountChangeResult {
                    outcome,
                    accounts: next.clone(),
                    leaving: None,
                };
                daemon.returns::<methods::AccountsSwitch>(result.clone());
                daemon.returns::<methods::AccountsRemove>(result);
                daemon.returns::<methods::AccountsList>(next.clone());
                let (switched, removed) = (
                    daemon.hold::<methods::AccountsSwitch>(),
                    daemon.hold::<methods::AccountsRemove>(),
                );
                vcx.update(|window, cx| match signs_out {
                    true => sign_out_active(&stores, window, cx),
                    false => change_account(&stores, switch.clone(), window, cx),
                });
                assert_eq!(answers(true, vcx), 1, "{what}");

                let mut lists = None;
                if news != News::With {
                    lists = Some(daemon.hold::<methods::AccountsList>());
                    stores.accounts.update(vcx, |a, cx| a.refresh(cx));
                }
                if news == News::Before {
                    drop(lists.take());
                    vcx.run_until_parked();
                    assert_eq!(typed(&pane, Prompts, vcx), None, "{what}: left");
                }
                drop((switched, removed));
                vcx.run_until_parked();
                let active = |vcx: &mut VisualTestContext| {
                    stores
                        .accounts
                        .read_with(vcx, |a, _| a.active().map(|a| a.id.clone()))
                };
                let is_after = news == News::After;
                assert_eq!(active(vcx).as_deref() == Some("a"), is_after, "{what}");
                drop(lists);
                vcx.run_until_parked();
                assert_eq!(active(vcx).as_deref(), Some("b"), "{what}");

                daemon.returns::<methods::AccountsList>(accounts([true, false]));
                signed_in(&stores, [true, false], vcx);
                for section in [Prompts, Tools] {
                    assert_eq!(typed(&pane, section, vcx), None, "{what}: {section:?}");
                }
                assert!(!vcx.update(|_, cx| has_edits(None, cx)), "{what}");
            }
        }
    }
}

/// With every account at once those of the ones that went go, and not those of one that is
/// there still: it wasn't signed out of.
#[gpui_kit::test]
fn signing_out_of_all_forgets_the_edits_of_those_that_went(cx: &mut TestAppContext) {
    let (_, stores, vcx) = workspace(cx);
    for stays in ["a", "b"] {
        let pane = opens(&stores, vcx);
        types(&pane, EDITORS[2], Some("i"), "High at six", vcx);
        signed_in(&stores, [false, true], vcx);
        types(&pane, EDITORS[2], Some("i"), "Low at noon", vcx);
        let mut left = accounts([false, true]);
        left.accounts.retain(|a| a.id == stays);
        vcx.update(|_, cx| signed_out_of_all(&stores.accounts, left, cx));
        vcx.run_until_parked();
        for (id, which) in [("a", [true, false]), ("b", [false, true])] {
            signed_in(&stores, which, vcx);
            let is_there = typed(&pane, Prompts, vcx).is_some();
            assert_eq!(is_there, id == stays, "{id}, {stays} stays");
        }
        vcx.update(|_, cx| forget(|_| true, cx));
        signed_in(&stores, [true, false], vcx);
    }
}

/// Sign In on an account's row opens the main window, for the sign-in, only once the
/// question about the other one's edits is answered, and not after Cancel. A switch that
/// somebody else had made by then counts: the edits are gone all the same.
#[gpui_kit::test]
fn a_sign_in_opens_the_window_once_the_question_is_answered(cx: &mut TestAppContext) {
    let (daemon, stores, vcx) = workspace(cx);
    daemon.returns::<methods::AccountsSwitch>(AccountChangeResult {
        outcome: AccountChangeOutcome::AlreadyActive,
        accounts: accounts([false, true]),
        leaving: None,
    });
    daemon.returns::<methods::AccountsList>(accounts([false, true]));
    let pane = opens(&stores, vcx);
    types(&pane, EDITORS[2], Some("i"), "High at six", vcx);
    let opened = Rc::new(Cell::new(0));
    let switch = AccountChange::Switch {
        account_id: "b".into(),
    };
    for (yes, opens) in [(false, 0), (true, 1)] {
        let counts = opened.clone();
        vcx.update(|window, cx| {
            let then = move |_: &mut App| counts.set(counts.get() + 1);
            change_account_then(&stores, switch.clone(), then, window, cx);
        });
        vcx.run_until_parked();
        assert_eq!(opened.get(), 0, "it is asked still");
        assert_eq!(answers(yes, vcx), 1);
        assert_eq!(opened.get(), opens, "yes: {yes}");
    }
    daemon.returns::<methods::AccountsList>(accounts([true, false]));
    signed_in(&stores, [true, false], vcx);
    assert_eq!(typed(&pane, Prompts, vcx), None, "discarded");
}

/// Sign Out's own question says it, and no other one follows.
#[gpui_kit::test]
fn signing_out_asks_once(cx: &mut TestAppContext) {
    let (daemon, stores, vcx) = workspace(cx);
    daemon.on::<methods::AccountsKeptOnlyHere>(|_| Ok(json!({"chats": false, "notes": false})));
    daemon.returns::<methods::AccountsRemove>(AccountChangeResult {
        outcome: AccountChangeOutcome::Done,
        accounts: list(vec![account("b", "Blake", true, true)]),
        leaving: None,
    });
    let pane = opens(&stores, vcx);
    types(&pane, EDITORS[2], Some("i"), "High at six", vcx);
    for (yes, sent) in [(false, 0), (true, 1)] {
        vcx.update(|window, cx| sign_out_active(&stores, window, cx));
        assert_eq!(answers(yes, vcx), 1);
        assert_eq!(answers(yes, vcx), 0, "a second question");
        assert_eq!(daemon.calls::<methods::AccountsRemove>().len(), sent);
        assert_eq!(typed(&pane, Prompts, vcx).is_some(), !yes);
    }
    assert!(!vcx.update(|_, cx| has_edits(None, cx)));
}

/// A sheet with nothing in it, or with something typed.
struct Sheet(bool);

impl gpui_kit::Render for Sheet {
    fn render(&mut self, _: &mut Window, _: &mut Context<Self>) -> impl gpui_kit::IntoElement {
        gpui_kit::div()
    }
}

impl sheet::SheetBody for Sheet {
    fn cancel(&mut self, _: &mut Window, cx: &mut Context<Self>) {
        sheet::dismiss(cx);
    }

    fn label(&self, _: &App) -> gpui_kit::SharedString {
        "Sheet".into()
    }

    fn unsaved(&self, _: &App) -> bool {
        self.0
    }
}

/// A sheet whose save is on its way.
struct Working;

impl gpui_kit::Render for Working {
    fn render(&mut self, _: &mut Window, _: &mut Context<Self>) -> impl gpui_kit::IntoElement {
        gpui_kit::div()
    }
}

impl sheet::SheetBody for Working {
    fn cancel(&mut self, _: &mut Window, _: &mut Context<Self>) {}

    fn label(&self, _: &App) -> gpui_kit::SharedString {
        "Working".into()
    }

    fn busy(&self, _: &App) -> bool {
        true
    }
}

/// The Dock, a shutdown and an update's installer ask the same, on the sheet that is down,
/// whether that would lose something itself or not.
#[gpui_kit::test]
fn an_end_from_outside_asks_about_edits(cx: &mut TestAppContext) {
    let (_, stores, vcx) = workspace(cx);
    assert!(vcx.update(|_, cx| may_quit(cx)).is_none(), "nothing typed");

    let pane = opens(&stores, vcx);
    types(&pane, EDITORS[2], Some("i"), "High at six", vcx);
    for (down, asked, may) in [
        (None, 1, true),
        (None, 1, false),
        (Some(false), 1, true),
        (Some(true), 1, true),
        (Some(true), 1, false),
    ] {
        if let Some(unsaved) = down {
            vcx.update(|window, cx| sheet::open(window, 400., cx, move |_, _| Sheet(unsaved)));
            vcx.run_until_parked();
        }
        let answer = vcx.update(|_, cx| may_quit(cx)).expect("a question");
        vcx.run_until_parked();
        if let Some(sheet) = vcx.update(|_, cx| sheet::current_window(cx)) {
            assert_ne!(sheet, pane.read_with(vcx, |p, _| p.window));
            let is_on_it = vcx.cx.update(|cx| question_up(sheet, cx));
            assert_eq!(is_on_it, asked == 1, "sheet {down:?}");
        }
        assert_eq!(answers(may, vcx), asked, "sheet {down:?}");
        assert_eq!(answer.now_or_never(), Some(may), "sheet {down:?}");
        let is_open = vcx.update(|_, cx| sheet::is_open(cx));
        assert_eq!(is_open, down.is_some(), "nothing is closed for it");
        vcx.update(|_, cx| sheet::dismiss(cx));
        vcx.run_until_parked();
    }

    // At work it would be cut off: no, also with nothing typed.
    vcx.update(|_, cx| pane.update(cx, |p, _| p.editors.clear()));
    vcx.update(|window, cx| sheet::open(window, 400., cx, move |_, _| Working));
    vcx.run_until_parked();
    let answer = vcx.update(|_, cx| may_quit(cx)).expect("a no");
    assert_eq!(
        (answers(true, vcx), answer.now_or_never()),
        (0, Some(false))
    );
    vcx.update(|_, cx| sheet::dismiss(cx));
    vcx.run_until_parked();
    types(&pane, EDITORS[2], Some("i"), "High at six", vcx);

    let told = Rc::new(Cell::new(0));
    let counts = told.clone();
    let asks = move || counts.set(counts.get() + 1);
    let mut installer = vcx.update(|_, cx| sheet::ready_for_installer(asks, cx));
    vcx.run_until_parked();
    assert_eq!(told.get(), 1, "its thread is told that it takes longer");
    assert_eq!((&mut installer).now_or_never(), None);
    assert_eq!(answers(true, vcx), 1);
    assert_eq!(installer.now_or_never(), Some(true));
}

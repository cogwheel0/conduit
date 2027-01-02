use std::cell::Cell;
use std::rc::Rc;

use conduit_protocol::{
    AccountChangeOutcome, AccountChangeResult, AccountList, WorkspaceKind, methods,
};
use gpui_kit::{AppContext as _, Entity, TestAppContext, VisualTestContext};
use serde_json::{Value, json};

use super::super::editor::bench::{detail, manages_all};
use super::*;
use crate::shell::sheet::HeldAnswers;
use crate::stores::accounts::tests::{account, list};
use crate::stores::navigation::WorkspaceSection::*;
use crate::stores::rpc::fake::FakeDaemon;
use crate::views::accounts::{change_account, sign_out_active};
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

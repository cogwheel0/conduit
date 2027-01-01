//! The code interpreter's row in the + menu, and its chip.

use super::*;

/// The + menu's rows as (label, disabled), with what the core says of the
/// interpreter.
fn rows(offered: bool, block: Option<&str>, cx: &mut TestAppContext) -> Vec<(String, bool)> {
    let daemon = FakeDaemon::new();
    daemon.returns::<conduit_protocol::methods::ComposerOptions>(ComposerOptions {
        code_interpreter: offered,
        code_interpreter_block: block.map(String::from),
        ..Default::default()
    });
    let (view, cx, _) = composer_on(daemon, cx);
    cx.update(|window, cx| {
        view.read(cx)
            .plus_rows(window, cx)
            .into_iter()
            .filter_map(|row| match row {
                PlusRow::Item {
                    label, disabled, ..
                } => Some((label, disabled)),
                _ => None,
            })
            .collect()
    })
}

/// Where the server leaves the code to a web browser, or a terminal is on, the row
/// is there but can't be chosen, and the line under it says why.
#[gpui_kit::test]
fn one_the_browser_would_run_is_greyed_and_says_why(cx: &mut TestAppContext) {
    let l10n = L10n::new("en");
    for (block, why) in [
        ("unsupportedEngine", l10n.code_interpreter_browser_engine()),
        ("terminalActive", l10n.code_interpreter_terminal_on()),
    ] {
        let rows = rows(true, Some(block), cx);
        let at = rows
            .iter()
            .position(|(label, _)| *label == l10n.code_interpreter())
            .expect("the row");
        assert!(rows[at].1, "it can be chosen");
        assert_eq!(rows[at + 1], (why, true));
    }
}

/// One that runs has no such line, and one that is not offered no row.
#[gpui_kit::test]
fn one_that_runs_or_is_not_offered_says_nothing(cx: &mut TestAppContext) {
    let l10n = L10n::new("en");
    let with = rows(true, None, cx);
    let without = rows(false, Some("noPermission"), cx);
    assert!(with.contains(&(l10n.code_interpreter(), false)));
    let labels = with
        .iter()
        .map(|r| &r.0)
        .filter(|l| **l != l10n.code_interpreter());
    assert!(
        labels.eq(without.iter().map(|r| &r.0)),
        "{with:?} {without:?}"
    );
}

/// A chosen one is on in the + menu and on its chip, also where it can't run:
/// there the chip says why.
#[gpui_kit::test]
fn a_chosen_one_is_on_in_the_menu_and_on_its_chip(cx: &mut TestAppContext) {
    let l10n = L10n::new("en");
    for (block, why) in [
        (None, serde_json::Value::Null),
        (
            Some("unsupportedEngine"),
            l10n.code_interpreter_browser_engine().into(),
        ),
    ] {
        let daemon = FakeDaemon::new();
        daemon.returns::<conduit_protocol::methods::ComposerOptions>(ComposerOptions {
            code_interpreter: true,
            code_interpreter_block: block.map(String::from),
            ..Default::default()
        });
        let (view, cx, _) = composer_on(daemon, cx);
        cx.update(|window, _| window.simulate_a11y_activation());
        view.update(cx, |c, cx| {
            c.composer.update(cx, |s, cx| {
                s.code_interpreter = true;
                cx.notify();
            })
        });
        cx.run_until_parked();
        cx.update(|window, _| window.refresh());
        cx.run_until_parked();
        let in_menu = cx.update(|window, cx| {
            view.read(cx)
                .plus_rows(window, cx)
                .into_iter()
                .find_map(|row| match row {
                    PlusRow::Item { label, checked, .. } if label == l10n.code_interpreter() => {
                        checked
                    }
                    _ => None,
                })
        });
        assert_eq!(in_menu, Some(true), "{block:?}");
        let tree = cx
            .update(|window, _| window.debug_a11y_tree_json())
            .unwrap();
        let tree: serde_json::Value = serde_json::from_str(&tree).unwrap();
        let chip = tree["nodes"]
            .as_object()
            .unwrap()
            .values()
            .map(|n| &n["aria"])
            .find(|a| a["role"] == "Switch" && a["label"] == l10n.code_interpreter())
            .expect("the chip");
        assert_eq!(chip["toggled"], "True", "{block:?}");
        assert_eq!(chip["description"], why, "{block:?}");
    }
}

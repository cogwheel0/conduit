//! The code interpreter's row in the + menu.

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

/// Where the server leaves the code to a web browser, the row is there but
/// can't be chosen, and the line under it says why.
#[gpui_kit::test]
fn one_the_browser_would_run_is_greyed_and_says_why(cx: &mut TestAppContext) {
    let l10n = L10n::new("en");
    let rows = rows(true, Some("unsupportedEngine"), cx);
    let at = rows
        .iter()
        .position(|(label, _)| *label == l10n.code_interpreter())
        .expect("the row");
    assert!(rows[at].1, "it can be chosen");
    assert_eq!(rows[at + 1], (l10n.code_interpreter_browser_engine(), true));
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

//! `$`: the skills on the chat's machine, behind the server's own.

use conduit_protocol::methods::SkillsSearch;

use super::*;
use crate::stores::rpc::fake::Hold;

/// The server has `Tide Tables`; the chat's machine answers `machine`.
fn daemon_with(machine: Result<serde_json::Value, conduit_daemon::RpcError>) -> FakeDaemon {
    let daemon = FakeDaemon::new();
    daemon.on::<SkillsSearch>(move |params| {
        if params["onTerminalOf"].is_object() {
            machine.clone()
        } else {
            Ok(serde_json::json!({"items": [{"id": "tide-tables", "name": "Tide Tables"}]}))
        }
    });
    daemon
}

fn typed<'a>(
    text: &str,
    daemon: &FakeDaemon,
    cx: &'a mut TestAppContext,
) -> (Entity<ChatComposer>, &'a mut VisualTestContext, Seen) {
    let (view, cx, seen) = composer_with(daemon, cx);
    let options = ComposerOptions {
        skills: true,
        ..Default::default()
    };
    set_options(&view, options, cx);
    cx.simulate_input(text);
    wait(cx);
    (view, cx, seen)
}

/// Answers one search of the two that wait, the machine's or the server's.
/// They go out together, in either order.
fn answers(of_the_machine: bool, daemon: &FakeDaemon, both: &Hold, cx: &mut VisualTestContext) {
    let calls = daemon.calls::<SkillsSearch>();
    let [.., first, last] = &calls[..] else {
        panic!("{calls:?}")
    };
    let of_machine = |call: &serde_json::Value| call["onTerminalOf"].is_object();
    assert_ne!(of_machine(first), of_machine(last));
    if of_machine(first) == of_the_machine {
        both.release_one();
    } else {
        both.release_newest();
    }
    cx.run_until_parked();
}

fn wait(cx: &mut VisualTestContext) {
    cx.executor()
        .advance_clock(std::time::Duration::from_millis(200));
    cx.run_until_parked();
}

fn rows(view: &Entity<ChatComposer>, cx: &mut VisualTestContext) -> Vec<(Option<String>, String)> {
    view.read_with(cx, |c, cx| c.menu_rows(cx))
        .expect("the menu")
        .1
}

fn chart() -> serde_json::Value {
    serde_json::json!({"items": [
        {"id": "terminal:chart%20it", "name": "Chart it", "onTerminal": true}
    ]})
}

#[gpui_kit::test]
fn the_servers_skills_come_at_once_and_the_machines_behind_them(cx: &mut TestAppContext) {
    let daemon = daemon_with(Ok(chart()));
    let held = daemon.hold::<SkillsSearch>();
    let (view, cx, seen) = typed("Go $", &daemon, cx);
    answers(false, &daemon, &held, cx);
    let server = (None, "Tide Tables".to_string());
    assert_eq!(rows(&view, cx), std::slice::from_ref(&server));
    held.release_one();
    cx.run_until_parked();
    let terminal = (Some("Terminal".to_string()), "Chart it".to_string());
    assert_eq!(rows(&view, cx), [server.clone(), terminal]);
    let asked = daemon.calls::<SkillsSearch>();
    assert_eq!(asked.len(), 2);
    assert!(asked.iter().any(|a| a["onTerminalOf"]["modelId"] == "k"));

    // Other words: the machine's rows for the last ones do not stay on.
    cx.simulate_input("c");
    wait(cx);
    answers(false, &daemon, &held, cx);
    assert_eq!(rows(&view, cx), [server]);
    held.release();
    cx.run_until_parked();
    assert_eq!(rows(&view, cx).len(), 2);

    cx.simulate_keystrokes("down enter enter");
    let sent = seen.borrow();
    let ChatComposerEvent::Submit { text, mentions } = &sent[0] else {
        panic!("{sent:?}")
    };
    assert_eq!(text, "Go $Chart it");
    assert_eq!(mentions[0].id, "terminal:chart%20it");
    assert_eq!(mentions[0].kind, conduit_protocol::MentionKind::Skill);
}

/// The machine may be the first to answer: its rows stay as the server's come
/// above them, also for the words typed on.
#[gpui_kit::test]
fn the_machines_skills_stay_as_the_servers_come(cx: &mut TestAppContext) {
    let daemon = daemon_with(Ok(chart()));
    let held = daemon.hold::<SkillsSearch>();
    let (view, cx, _) = typed("$", &daemon, cx);
    let server = (None, "Tide Tables".to_string());
    let terminal = (Some("Terminal".to_string()), "Chart it".to_string());
    answers(true, &daemon, &held, cx);
    assert_eq!(rows(&view, cx), std::slice::from_ref(&terminal));
    held.release_one();
    cx.run_until_parked();
    assert_eq!(rows(&view, cx), [server.clone(), terminal.clone()]);

    cx.simulate_input("c");
    wait(cx);
    answers(true, &daemon, &held, cx);
    held.release();
    cx.run_until_parked();
    assert_eq!(rows(&view, cx), [server, terminal]);
}

/// The lit row is in view, wherever the arrow keys take it: under the two
/// lists' heading, and in a menu under one of its own.
#[gpui_kit::test]
fn the_arrow_keys_keep_the_lit_row_in_view(cx: &mut TestAppContext) {
    let list = |of: &str, machine: bool| {
        let items: Vec<_> = (0..8)
            .map(|n| serde_json::json!({"id": format!("{of}{n}"), "name": of, "onTerminal": machine}))
            .collect();
        serde_json::json!({ "items": items })
    };
    for both in [true, false] {
        let daemon = FakeDaemon::new();
        let (server, machine) = (list("tide", false), list("terminal:chart", true));
        daemon.on::<SkillsSearch>(move |params| {
            Ok(match params["onTerminalOf"].is_object() {
                false => server.clone(),
                true if both => machine.clone(),
                true => serde_json::json!({"items": []}),
            })
        });
        let (view, cx, _) = typed("$", &daemon, cx);
        let count = rows(&view, cx).len();
        assert_eq!(count, if both { 16 } else { 8 });
        let mut keys = vec!["up"];
        keys.extend(vec!["up"; count - 1]);
        keys.extend(vec!["down"; count]);
        for (step, key) in keys.into_iter().enumerate() {
            cx.simulate_keystrokes(key);
            cx.run_until_parked();
            let menu = cx.debug_bounds("composer-menu").expect("the menu");
            let lit = cx.debug_bounds("composer-menu-lit").expect("a lit row");
            assert!(
                menu.top() <= lit.top() && lit.bottom() <= menu.bottom(),
                "both {both}, step {step}: {lit:?} in {menu:?}"
            );
        }
    }
}

/// A machine that fails, and a daemon that knows no machine's skills and
/// answers with the server's: the menu is as it was before there were any.
#[gpui_kit::test]
fn without_a_machines_answer_the_servers_skills_stay(cx: &mut TestAppContext) {
    let older = serde_json::json!({"items": [{"id": "tide-tables", "name": "Tide Tables"}]});
    for machine in [
        Err(conduit_daemon::RpcError::new(
            conduit_protocol::ErrorCode::ConnectionFailed,
        )),
        Ok(older),
    ] {
        let daemon = daemon_with(machine);
        let (view, cx, _) = typed("$", &daemon, cx);
        assert_eq!(daemon.calls::<SkillsSearch>().len(), 2);
        assert_eq!(rows(&view, cx), [(None, "Tide Tables".to_string())]);
    }
}

/// That nothing matches is known only once the machine has answered too.
#[gpui_kit::test]
fn nothing_matches_once_both_have_said_so(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    daemon.returns::<SkillsSearch>(Default::default());
    let held = daemon.hold::<SkillsSearch>();
    let (view, cx, _) = typed("$", &daemon, cx);
    answers(false, &daemon, &held, cx);
    let l10n = L10n::new("en");
    let said = |cx: &mut VisualTestContext| {
        view.read_with(cx, |c, cx| {
            empty_menu::text(TriggerKind::Skill, false, c.composer.read(cx), &l10n).1
        })
    };
    assert_eq!(said(cx), l10n.desktop_loading());
    held.release();
    cx.run_until_parked();
    assert_eq!(said(cx), l10n.desktop_no_skills_match());
}

/// Opened again, the menu asks the machine anew: another may be chosen now.
#[gpui_kit::test]
fn a_menu_opened_again_lists_no_other_machines_skills(cx: &mut TestAppContext) {
    let daemon = daemon_with(Ok(chart()));
    let (view, cx, _) = typed("$", &daemon, cx);
    assert_eq!(rows(&view, cx).len(), 2);
    cx.simulate_keystrokes("backspace");
    let machine = daemon.hold::<SkillsSearch>();
    cx.simulate_input("$");
    wait(cx);
    assert_eq!(rows(&view, cx), [(None, "Tide Tables".to_string())]);
    machine.release();
    cx.run_until_parked();
    assert_eq!(rows(&view, cx).len(), 2);
}

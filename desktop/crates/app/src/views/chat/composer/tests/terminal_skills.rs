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

/// The message box at the window's end, with the room over it that its menu takes.
struct Low(Entity<ChatComposer>);

impl Render for Low {
    fn render(&mut self, _: &mut Window, _: &mut Context<Self>) -> impl IntoElement {
        let low = div().size_full().flex().flex_col().justify_end();
        low.child(self.0.clone())
    }
}

fn typed<'a>(
    text: &str,
    daemon: &FakeDaemon,
    cx: &'a mut TestAppContext,
) -> (Entity<ChatComposer>, &'a mut VisualTestContext, Seen) {
    let (view, cx, seen) = composer_with(daemon, cx);
    let low = view.clone();
    cx.update(|window, cx| window.replace_root(cx, |_, _| Low(low)));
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

/// A machine that fails: the menu is as it was before there were any.
#[gpui_kit::test]
fn without_a_machines_answer_the_servers_skills_stay(cx: &mut TestAppContext) {
    let daemon = daemon_with(Err(conduit_daemon::RpcError::new(
        conduit_protocol::ErrorCode::ConnectionFailed,
    )));
    let (view, cx, _) = typed("$", &daemon, cx);
    assert_eq!(daemon.calls::<SkillsSearch>().len(), 2);
    assert_eq!(rows(&view, cx), [(None, "Tide Tables".to_string())]);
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

/// The machine answers first and a skill of its is lit: as the server's rows come
/// above, it stays lit and in view, and Enter takes that one.
#[gpui_kit::test]
fn the_lit_skill_stays_lit_as_rows_come_above_it(cx: &mut TestAppContext) {
    let named = |of: &str, machine: bool| {
        let items: Vec<_> = (0..8)
            .map(|n| {
                serde_json::json!({
                    "id": format!("{of}{n}"), "name": format!("{of} {n}"), "onTerminal": machine
                })
            })
            .collect();
        serde_json::json!({ "items": items })
    };
    for (keys, lit) in [("", "chart 0"), ("down down", "chart 2"), ("up", "chart 7")] {
        let daemon = FakeDaemon::new();
        let (server, machine) = (named("tide", false), named("chart", true));
        daemon.on::<SkillsSearch>(move |params| {
            Ok(match params["onTerminalOf"].is_object() {
                true => machine.clone(),
                false => server.clone(),
            })
        });
        let held = daemon.hold::<SkillsSearch>();
        let (view, cx, _) = typed("$", &daemon, cx);
        answers(true, &daemon, &held, cx);
        assert_eq!(rows(&view, cx).len(), 8);
        cx.simulate_keystrokes(keys);
        held.release();
        cx.run_until_parked();
        assert_eq!(rows(&view, cx).len(), 16);
        let menu = cx.debug_bounds("composer-menu").expect("the menu");
        let row = cx.debug_bounds("composer-menu-lit").expect("a lit row");
        assert!(
            menu.top() <= row.top() && row.bottom() <= menu.bottom(),
            "{lit}: {row:?} in {menu:?}"
        );
        cx.simulate_keystrokes("enter");
        assert_eq!(value(&view, cx), format!("${lit} "));
    }
}

/// The same after the words change, with the machine's rows still there from before.
#[gpui_kit::test]
fn a_skill_kept_from_the_words_before_stays_lit(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    daemon.on::<SkillsSearch>(|params| {
        let tide = serde_json::json!({"items": [{"id": "tide", "name": "Tide"}]});
        Ok(match params["onTerminalOf"].is_object() {
            true => chart(),
            false if params["query"] == "c" => serde_json::json!({"items": []}),
            false => tide,
        })
    });
    let (view, cx, _) = typed("$c", &daemon, cx);
    assert_eq!(rows(&view, cx).len(), 1);
    let held = daemon.hold::<SkillsSearch>();
    cx.simulate_keystrokes("backspace");
    wait(cx);
    answers(true, &daemon, &held, cx);
    assert_eq!(rows(&view, cx).len(), 1);
    held.release();
    cx.run_until_parked();
    assert_eq!(rows(&view, cx).len(), 2);
    cx.simulate_keystrokes("enter");
    assert_eq!(value(&view, cx), "$Chart it ");
}

/// Each model's machine has a skill named after it.
fn per_model(
    cx: &mut TestAppContext,
) -> (FakeDaemon, Entity<ChatComposer>, &mut VisualTestContext) {
    let daemon = FakeDaemon::new();
    daemon.on::<SkillsSearch>(|params| {
        let model = &params["onTerminalOf"]["modelId"];
        Ok(match model.as_str() {
            Some(id) => serde_json::json!({"items": [
                {"id": format!("terminal:{id}"), "name": format!("Of {id}"), "onTerminal": true}
            ]}),
            None => serde_json::json!({"items": []}),
        })
    });
    let (view, cx, _) = typed("", &daemon, cx);
    (daemon, view, cx)
}

fn names(view: &Entity<ChatComposer>, cx: &mut VisualTestContext) -> Vec<String> {
    rows(view, cx).into_iter().map(|(_, name)| name).collect()
}

/// Names `id` with `@` for the next message, or takes that back.
fn at_model(id: Option<&str>, view: &Entity<ChatComposer>, cx: &mut VisualTestContext) {
    let model = id.map(|id| {
        serde_json::from_value(serde_json::json!({"id": id, "name": id})).expect("a model")
    });
    let store = view.read_with(cx, |c, _| c.composer.clone());
    store.update(cx, |s, cx| s.set_mention(model, cx));
    cx.run_until_parked();
}

/// The model named with `@` is the one whose machine the next message runs on.
#[gpui_kit::test]
fn the_machine_is_the_one_of_the_model_named_for_the_message(cx: &mut TestAppContext) {
    let (_, view, cx) = per_model(cx);
    at_model(Some("wren"), &view, cx);
    cx.simulate_input("$");
    wait(cx);
    assert_eq!(names(&view, cx), ["Of wren"]);
}

/// The model is changed while the menu is open: the rows of the machine before go at
/// once, its late answer isn't taken, and the other machine is asked by itself.
#[gpui_kit::test]
fn another_model_while_the_menu_is_open_takes_its_own_machine(cx: &mut TestAppContext) {
    let (daemon, view, cx) = per_model(cx);
    cx.simulate_input("$");
    wait(cx);
    assert_eq!(names(&view, cx), ["Of k"]);

    at_model(Some("wren"), &view, cx);
    assert!(names(&view, cx).is_empty());
    let late = daemon.hold::<SkillsSearch>();
    wait(cx);
    at_model(Some("heron"), &view, cx);
    late.release();
    cx.run_until_parked();
    assert!(
        names(&view, cx).is_empty(),
        "the late answer of the one before"
    );
    wait(cx);
    assert_eq!(names(&view, cx), ["Of heron"]);

    // Picked for the chat, not for one message.
    at_model(None, &view, cx);
    let list = |selected: &str, revision| conduit_protocol::ModelList {
        models: ["k", "egret"]
            .map(|id| {
                serde_json::from_value(serde_json::json!({"id": id, "name": id})).expect("a model")
            })
            .to_vec(),
        selected_id: Some(selected.into()),
        revision,
        ..Default::default()
    };
    daemon.returns::<conduit_protocol::methods::ModelsList>(list("k", 1));
    let store = view.read_with(cx, |c, _| c.composer.clone());
    store.update(cx, |s, cx| s.refresh_models(cx));
    cx.run_until_parked();
    daemon.returns::<conduit_protocol::methods::ModelsList>(list("egret", 2));
    daemon.returns::<conduit_protocol::methods::ModelsSelect>(list("egret", 2));
    store.update(cx, |s, cx| s.select_model("egret", cx));
    wait(cx);
    assert_eq!(names(&view, cx), ["Of egret"]);
}

/// A skill picked before the model was changed to one that can't use it is said, once,
/// and again after a model between that could.
#[gpui_kit::test]
fn a_skill_the_model_cannot_use_is_said(cx: &mut TestAppContext) {
    let daemon = daemon_with(Ok(serde_json::json!({"items": []})));
    let (view, cx, _) = typed("Go $", &daemon, cx);
    cx.simulate_keystrokes("enter");
    let store = view.read_with(cx, |c, _| c.composer.clone());
    let said = Rc::new(RefCell::new(vec![]));
    let told = said.clone();
    let _watch = cx.update(|_, cx| {
        cx.subscribe(&store, move |_, event, cx| {
            told.borrow_mut()
                .extend(crate::views::chat::composer_notices::composer_notice(
                    cx.l10n(),
                    event,
                ));
        })
    });
    let goes_to = |skills: bool, cx: &mut VisualTestContext| {
        daemon.returns::<conduit_protocol::methods::ComposerOptions>(ComposerOptions {
            skills,
            ..Default::default()
        });
        // As the daemon answers for the model chosen: none counts before that.
        store.update(cx, |s, cx| s.refresh_options(cx));
        cx.run_until_parked();
        said.borrow_mut().split_off(0)
    };
    assert!(goes_to(true, cx).is_empty());
    let text = L10n::new("en").composer_skills_left_out("Tide Tables");
    assert_eq!(goes_to(false, cx), std::slice::from_ref(&text));
    assert!(goes_to(false, cx).is_empty(), "said twice");
    assert!(goes_to(true, cx).is_empty());
    assert_eq!(goes_to(false, cx), [text]);

    // Another chat opens, on such a model: the skill stays behind with its words.
    assert!(goes_to(true, cx).is_empty());
    daemon.returns::<conduit_protocol::methods::DraftsGet>(conduit_protocol::Draft::default());
    let words = value(&view, cx);
    store.update(cx, |s, cx| {
        let other = crate::stores::composer::DraftKey {
            chat_id: Some("c2".into()),
            folder_id: None,
        };
        s.switch_draft(Some(other), &words, cx)
    });
    assert!(goes_to(false, cx).is_empty());
    assert_eq!(value(&view, cx), "");
}

/// A model named with `@` for one message counts, and not the chat's: one that can't use
/// the skill is told of, and what was said goes with it.
#[gpui_kit::test]
fn a_skill_the_model_of_one_message_cannot_use_is_said(cx: &mut TestAppContext) {
    let daemon = daemon_with(Ok(serde_json::json!({"items": []})));
    let (view, cx, _) = typed("Go $", &daemon, cx);
    cx.simulate_keystrokes("enter");
    let store = view.read_with(cx, |c, _| c.composer.clone());
    let said = Rc::new(RefCell::new(vec![]));
    let told = said.clone();
    let _watch = cx.update(|_, cx| {
        cx.subscribe(&store, move |_, event, _| match event {
            ComposerEvent::SkillsLeftOut { names } => told.borrow_mut().push(names.join(", ")),
            ComposerEvent::SkillsBack => told.borrow_mut().push("back".into()),
            _ => {}
        })
    });
    daemon.on::<conduit_protocol::methods::ComposerOptions>(|p| {
        Ok(serde_json::json!({"skills": p["modelId"] != "reef"}))
    });
    store.update(cx, |s, cx| s.refresh_options(cx));
    cx.run_until_parked();
    let goes_to = |id: Option<&str>, cx: &mut VisualTestContext| {
        let model =
            id.map(|id| serde_json::from_value(serde_json::json!({"id": id, "name": id})).unwrap());
        store.update(cx, |s, cx| s.set_mention(model, cx));
        cx.run_until_parked();
        said.borrow_mut().split_off(0)
    };
    assert_eq!(goes_to(Some("reef"), cx), ["Tide Tables"]);
    assert_eq!(goes_to(Some("heron"), cx), ["back"]);
    assert_eq!(goes_to(Some("reef"), cx), ["Tide Tables"], "another time");
    assert_eq!(goes_to(None, cx), ["back"]);
}

/// In a tall draft the menu hangs from the line of its `$`, and has the room over that line,
/// not only what is over the box.
#[gpui_kit::test]
fn the_menu_of_a_tall_draft_has_the_room_over_its_line(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    daemon.on::<SkillsSearch>(|params| {
        let count = if params["onTerminalOf"].is_object() {
            0
        } else {
            16
        };
        let items: Vec<_> = (0..count)
            .map(|n| serde_json::json!({"id": format!("tide{n}"), "name": "tide"}))
            .collect();
        Ok(serde_json::json!({ "items": items }))
    });
    let (view, cx, _) = typed("", &daemon, cx);
    cx.simulate_resize(gpui_kit::size(px(720.), px(320.)));
    view.update_in(cx, |c, window, cx| {
        c.set_text(&"Low tide\n".repeat(9), window, cx)
    });
    cx.run_until_parked();
    cx.simulate_input("$");
    wait(cx);
    cx.update(|window, cx| window.draw(cx).clear(cx));
    let menu = cx.debug_bounds("composer-menu").expect("the menu");
    let over_the_box = view.read_with(cx, |c, _| c.room_above());
    assert!(
        menu.top() >= px(0.) && menu.size.height > px(over_the_box + 40.),
        "{menu:?}, {over_the_box} over the box"
    );
}

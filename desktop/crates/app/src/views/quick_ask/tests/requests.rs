//! What waits on the user in Quick Ask's chat is asked there.

use super::*;
use crate::actions::{AllowRequest, DenyRequest};
use crate::views::approvals::ApprovalsView;
use conduit_protocol::{AcceptedResult, UiRequest, UiRequestKind};

fn asked(id: &str, kind: UiRequestKind, chat: Option<&str>) -> UiRequest {
    serde_json::from_value(serde_json::json!({
        "requestId": id,
        "kind": kind,
        "messageCode": "server.prompt",
        "messageArgs": {"title": "Switch to Harbour?"},
        "detail": chat.map(|c| serde_json::json!({"chatId": c})).unwrap_or_default(),
        "defaultChoice": "deny",
    }))
    .unwrap()
}

/// Each kind that names Quick Ask's chat shows there, and in the main window
/// only with that chat open; one that names none, or another, does not.
#[gpui_kit::test]
fn a_question_shows_where_its_message_was_sent_from(cx: &mut TestAppContext) {
    let (daemon, stores, view, vcx, _temp) = bench(cx);
    daemon.returns::<methods::UiRespond>(AcceptedResult { accepted: true });
    let main = vcx.update(|window, cx| cx.new(|cx| ApprovalsView::new(stores.clone(), window, cx)));
    view.update_in(vcx, |v, window, cx| {
        v.open_chat("chat-q".into(), window, cx);
        v.focus_composer(window, cx);
    });
    vcx.run_until_parked();
    let shown = |vcx: &mut VisualTestContext| {
        vcx.update(|_, cx| {
            (
                view.read(cx).requests.approvals.read(cx).has_request(cx),
                main.read(cx).has_request(cx),
            )
        })
    };
    let ask = |vcx: &mut VisualTestContext, request: UiRequest| {
        stores
            .ui_requests
            .update(vcx, |u, cx| u.on_request(request, cx));
        vcx.run_until_parked();
    };
    let settle = |vcx: &mut VisualTestContext, id: &str| {
        stores.ui_requests.update(vcx, |u, cx| u.on_settled(id, cx));
        vcx.run_until_parked();
    };

    for kind in [
        UiRequestKind::Confirm,
        UiRequestKind::McpApproval,
        UiRequestKind::HermesDecision,
        UiRequestKind::HermesModelSwitch,
    ] {
        ask(vcx, asked("mine", kind, Some("chat-q")));
        assert_eq!(shown(vcx), (true, false), "{kind:?}");
        settle(vcx, "mine");
    }
    for chat in [None, Some("chat-other")] {
        ask(vcx, asked("theirs", UiRequestKind::Confirm, chat));
        assert_eq!(shown(vcx), (false, true), "{chat:?}");
        settle(vcx, "theirs");
    }

    // Its shortcuts answer it in the panel.
    for (id, choice) in [("yes", "allow"), ("no", "deny")] {
        ask(vcx, asked(id, UiRequestKind::Confirm, Some("chat-q")));
        if choice == "allow" {
            vcx.dispatch_action(AllowRequest);
        } else {
            vcx.dispatch_action(DenyRequest);
        }
        vcx.run_until_parked();
        let sent = daemon.calls::<methods::UiRespond>();
        let last = sent.last().expect("answered");
        assert_eq!(
            (&last["requestId"], &last["choice"]),
            (&id.into(), &choice.into())
        );
        settle(vcx, id);
    }

    // The main window opens the chat: asked in both. Quick Ask lets it go:
    // asked in the main window, whatever it shows.
    ask(vcx, asked("both", UiRequestKind::Confirm, Some("chat-q")));
    stores.navigation.update(vcx, |n, cx| n.open("chat-q", cx));
    vcx.run_until_parked();
    assert_eq!(shown(vcx), (true, true));
    stores.navigation.update(vcx, |n, cx| n.new_chat(false, cx));
    vcx.run_until_parked();
    assert_eq!(shown(vcx), (true, false));
    view.update_in(vcx, |v, window, cx| v.new_chat(window, cx));
    vcx.run_until_parked();
    assert_eq!(shown(vcx), (false, true));
}

/// A question up while its chat gets the server's id stays in Quick Ask.
#[gpui_kit::test]
fn a_question_stays_while_its_chat_gets_another_id(cx: &mut TestAppContext) {
    let (_daemon, stores, view, vcx, _temp) = bench(cx);
    let main = vcx.update(|window, cx| cx.new(|cx| ApprovalsView::new(stores.clone(), window, cx)));
    view.update_in(vcx, |v, window, cx| {
        v.open_chat("local:1".into(), window, cx)
    });
    vcx.run_until_parked();
    for kind in [UiRequestKind::Confirm, UiRequestKind::HermesModelSwitch] {
        let id = format!("{kind:?}");
        let question = asked(&id, kind, Some("local:1"));
        stores
            .ui_requests
            .update(vcx, |u, cx| u.on_request(question, cx));
        vcx.update(|_, cx| stores.on_route_remap("local:1".into(), "c42".into(), cx));
        vcx.run_until_parked();
        let shown = vcx.update(|_, cx| {
            (
                view.read(cx).requests.approvals.read(cx).has_request(cx),
                main.read(cx).has_request(cx),
                stores.ui_requests.read(cx).waits_in_chat("c42"),
            )
        });
        assert_eq!(shown, (true, false, true), "{kind:?}");
        stores
            .ui_requests
            .update(vcx, |u, cx| u.on_settled(&id, cx));
    }
}

/// A closed editor sends focus to the message box: Quick Ask's own.
#[gpui_kit::test]
fn a_closed_editor_gives_the_caret_to_quick_asks_message_box(cx: &mut TestAppContext) {
    let (_daemon, _stores, view, vcx, _temp) = bench(cx);
    view.update_in(vcx, |v, window, cx| {
        v.focus_composer(window, cx);
        window.focus(&v.focus, cx);
    });
    vcx.run_until_parked();
    vcx.dispatch_action(crate::actions::FocusComposer);
    vcx.run_until_parked();
    vcx.simulate_input("And the tides");
    let typed = view.read_with(vcx, |v, cx| v.composer.read(cx).text(cx));
    assert_eq!(typed, "And the tides");
}

/// A click on a card's button takes no focus itself, and leaves the keyboard
/// with the message box.
#[gpui_kit::test]
fn typing_goes_on_after_a_click_on_a_card(cx: &mut TestAppContext) {
    let (daemon, stores, view, vcx, _temp) = bench(cx);
    daemon.returns::<methods::UiRespond>(AcceptedResult { accepted: true });
    // A window in the back has no focus to tell of.
    vcx.update(|window, _| window.activate_window());
    view.update_in(vcx, |v, window, cx| {
        v.open_chat("chat-q".into(), window, cx);
        v.focus_composer(window, cx);
    });
    let request = asked("mine", UiRequestKind::Confirm, Some("chat-q"));
    (stores.ui_requests).update(vcx, |u, cx| u.on_request(request, cx));
    draw(vcx);
    view.update_in(vcx, |v, window, cx| window.focus(&v.focus, cx));
    draw(vcx);
    vcx.simulate_input("And the tides");
    let typed = view.read_with(vcx, |v, cx| v.composer.read(cx).text(cx));
    assert_eq!(typed, "And the tides");
}

fn draw(vcx: &mut VisualTestContext) {
    vcx.update(|window, cx| window.draw(cx).clear(cx));
    vcx.run_until_parked();
    vcx.update(|window, cx| window.draw(cx).clear(cx));
}

/// In a panel of the smallest size, the longest cards leave their buttons and
/// the message box inside it, also with a long draft, and what they ask
/// scrolls.
#[gpui_kit::test]
fn a_long_card_keeps_its_buttons_and_the_message_box_in_the_panel(cx: &mut TestAppContext) {
    let (daemon, stores, view, vcx, _temp) = bench(cx);
    let long = "Read the tide tables of every harbour. ".repeat(30);
    let options: Vec<_> = (0..20)
        .map(|i| serde_json::json!({"label": format!("Harbour {i}"), "description": "Calm"}))
        .collect();
    let live = serde_json::json!({
        "id": "live:1", "chatId": "chat-q", "kind": "askUser",
        "questions": [{"id": "q", "header": "Harbour", "question": long, "options": options,
            "allowOther": true}],
    });
    let (w, h) = crate::shell::placement::QUICK_ASK_SIZE;
    let panel = gpui_kit::size(gpui_kit::px(w as f32), gpui_kit::px(h as f32));
    vcx.simulate_resize(panel);
    // The card stands where it goes at once.
    vcx.update(|_, cx| cx.set_reduce_motion(true));
    view.update_in(vcx, |v, window, cx| {
        v.open_chat("chat-q".into(), window, cx);
    });
    vcx.run_until_parked();
    let inside = |vcx: &mut VisualTestContext, what: &str| {
        // The last card has gone, and the message box is measured.
        for _ in 0..30 {
            vcx.executor()
                .advance_clock(std::time::Duration::from_millis(16));
            vcx.update(|window, _| window.refresh());
            vcx.run_until_parked();
        }
        let card = vcx.debug_bounds("approval-card").expect("card");
        let buttons = vcx.debug_bounds("approval-buttons").expect("buttons");
        let composer = vcx.debug_bounds("quick-ask-composer").expect("composer");
        let at = [card, buttons, composer].map(|b| (b.top(), b.bottom()));
        let edges = [
            gpui_kit::px(40.),
            card.top(),
            buttons.top(),
            buttons.bottom(),
            card.bottom(),
            composer.top(),
            composer.bottom(),
            panel.height - gpui_kit::px(28.),
        ];
        assert!(edges.is_sorted(), "{what}: {at:?}");
    };
    for (draft, words) in [
        ("no draft", ""),
        ("a long draft", "And then\n\n\n\n\n\n\n\n\nhome"),
    ] {
        view.update_in(vcx, |v, window, cx| {
            v.composer.update(cx, |c, cx| c.set_text(words, window, cx))
        });
        let mut request = asked("long", UiRequestKind::ToolApproval, Some("chat-q"));
        request.message_args.insert("message".into(), long.clone());
        stores
            .ui_requests
            .update(vcx, |u, cx| u.on_request(request, cx));
        inside(vcx, &format!("a tool approval, {draft}"));
        stores
            .ui_requests
            .update(vcx, |u, cx| u.on_settled("long", cx));

        let prompt = live.clone();
        daemon.on::<methods::ChatPromptsGet>(move |_| {
            Ok(serde_json::json!({"chatId": "chat-q", "prompt": prompt}))
        });
        let store = view.read_with(vcx, |v, _| v.chat.as_ref().unwrap().store.clone());
        let event = |prompt: serde_json::Value| {
            conduit_protocol::Event::ChatPromptsChanged(
                serde_json::from_value(serde_json::json!({"chatId": "chat-q", "prompt": prompt}))
                    .unwrap(),
            )
        };
        store.update(vcx, |s, cx| s.on_event(&event(live.clone()), cx));
        inside(vcx, &format!("a question with many options, {draft}"));
        store.update(vcx, |s, cx| s.on_event(&event(serde_json::Value::Null), cx));
        vcx.run_until_parked();
    }
}

/// A tool approval drawn, then covered by a form of the same chat that is not
/// filled in: neither key reaches the approval. Once the form has gone, it
/// does.
#[gpui_kit::test]
fn a_key_never_answers_the_card_under_the_one_shown(cx: &mut TestAppContext) {
    let (daemon, stores, view, vcx, _temp) = bench(cx);
    daemon.on::<methods::ChatPromptsGet>(|_| {
        Ok(serde_json::json!({"chatId": "chat-q", "prompt": {
            "id": "live:1", "chatId": "chat-q", "kind": "toolApproval", "title": "tide_table",
        }}))
    });
    daemon.on::<methods::ChatPromptsDecide>(|_| Ok(serde_json::json!({"accepted": true})));
    view.update_in(vcx, |v, window, cx| {
        v.open_chat("chat-q".into(), window, cx);
        v.focus_composer(window, cx);
    });
    vcx.run_until_parked();
    assert!(view.read_with(vcx, |v, cx| v.requests.prompt.read(cx).has_prompt(cx)));

    let mut form = asked("form", UiRequestKind::HermesClarify, Some("chat-q"));
    form.detail["questions"] = serde_json::json!([
        {"id": "q1", "text": "Which room?", "choices": [{"value": "a"}]},
    ]);
    stores
        .ui_requests
        .update(vcx, |u, cx| u.on_request(form, cx));
    vcx.run_until_parked();
    vcx.dispatch_action(AllowRequest);
    vcx.run_until_parked();
    assert!(daemon.calls::<methods::ChatPromptsDecide>().is_empty());

    stores
        .ui_requests
        .update(vcx, |u, cx| u.on_settled("form", cx));
    vcx.run_until_parked();
    vcx.dispatch_action(AllowRequest);
    vcx.run_until_parked();
    assert_eq!(daemon.calls::<methods::ChatPromptsDecide>().len(), 1);
}

/// Left while its answer is being written, a held question alerts a second
/// later: what the answer adds is no change of what is seen.
#[gpui_kit::test]
fn an_answer_that_goes_on_does_not_put_an_alert_off(cx: &mut TestAppContext) {
    use crate::desktop::alerts;
    let (daemon, stores, view, vcx, _temp) = bench(cx);
    daemon.returns::<methods::ChatsSetShown>(conduit_protocol::OkResult { ok: true });
    vcx.update(|_, cx| crate::install_state_for_test(stores.clone(), cx));
    view.update_in(vcx, |v, window, cx| {
        v.open_chat("chat-q".into(), window, cx);
        v.set_shown(true, cx);
    });
    vcx.run_until_parked();
    let held = asked("r1", UiRequestKind::Confirm, Some("chat-q"));
    vcx.update(|_, cx| alerts::hold_for_test(&held, cx));
    let store = view.read_with(vcx, |v, _| v.chat.as_ref().unwrap().store.clone());
    view.update(vcx, |v, cx| v.set_shown(false, cx));
    for _ in 0..3 {
        vcx.run_until_parked();
        vcx.executor().advance_clock(alerts::LEAVING_SETTLES / 2);
        store.update(vcx, |_, cx| cx.notify());
    }
    vcx.run_until_parked();
    assert_eq!(daemon.calls::<methods::NotificationsRoute>().len(), 1);
}

/// The menu bar offers what works in the panel, which has the keyboard and is never the
/// application's main window, and nothing of the chat behind. Stop Generating is Esc's key,
/// which closes the panel; from the menu it stops the panel's answer and leaves it open.
#[gpui_kit::test]
fn the_menu_bar_offers_only_what_works_in_quick_ask(cx: &mut TestAppContext) {
    use crate::stores::chat::{PendingMessage, TurnOptions};
    let (daemon, stores, behind, vcx, _temp) = bench(cx);
    daemon.on::<methods::ChatsGet>(|_| {
        Ok(serde_json::json!({"chat": {
            "summary": {"id": "chat-q", "title": "Tides", "updatedAtMs": 1}, "messages": [],
        }}))
    });
    daemon.returns::<methods::TurnsSend>(conduit_protocol::SendTurnAccepted {
        chat_id: "chat-q".into(),
        user_message_id: "u1".into(),
        assistant_message_id: "a1".into(),
    });
    daemon.returns::<methods::TurnsStop>(conduit_protocol::StoppedResult { stopped: true });
    vcx.update(|window, _| window.activate_window());
    let settings = behind.read_with(vcx, |v, _| v.settings.clone());
    let bounds = gpui_kit::Bounds::new(Default::default(), gpui_kit::size(px(720.), px(320.)));
    let options = conduit_components::window::quick_ask_options(bounds, true);
    let panel = vcx.cx.update(|cx| {
        cx.open_window(options, |window, cx| {
            cx.new(|cx| QuickAskView::new(stores, settings, window, cx))
        })
    });
    let panel = panel.unwrap();
    let view = panel.root(&mut vcx.cx).unwrap();
    let vcx = &mut VisualTestContext::from_window(panel.into(), &vcx.cx);
    view.update_in(vcx, |v, window, cx| {
        v.open_chat("chat-q".into(), window, cx);
        v.focus_composer(window, cx);
    });
    let offered = crate::menus::tests::offered_in(panel.into(), &mut vcx.cx);
    let expected = [
        "Zoom In",
        "Zoom Out",
        "Go to Message Field",
        "Ask Conduit",
        "Stop Generating",
    ];
    assert_eq!(offered, expected);
    let platforms = vcx.cx.update(|cx| cx.active_window());
    assert_ne!(platforms, Some(panel.into()), "the premise");

    let hides = std::rc::Rc::new(std::cell::Cell::new(0));
    vcx.update(|_, cx| {
        let hides = hides.clone();
        cx.subscribe(&view, move |_, e: &QuickAskEvent, _| {
            hides.set(hides.get() + usize::from(matches!(e, QuickAskEvent::Hide)))
        })
        .detach();
        cx.bind_keys([gpui_kit::KeyBinding::new(
            "escape",
            crate::actions::StopGenerating,
            None,
        )]);
    });
    let store = view.read_with(vcx, |v, _| v.chat.as_ref().unwrap().store.clone());
    store.update(vcx, |s, cx| {
        let turn = TurnOptions::default().into_turn("When is low tide?".into(), None, false);
        s.send(turn, PendingMessage::new("When is low tide?"), cx)
            .detach();
    });
    vcx.run_until_parked();
    assert!(store.read_with(vcx, |s, _| s.stoppable()));
    vcx.cx
        .update(|cx| cx.dispatch_action(&crate::actions::StopGenerating));
    vcx.run_until_parked();
    let stopped = daemon.calls::<methods::TurnsStop>();
    assert_eq!(stopped, [serde_json::json!({"chatId": "chat-q"})]);
    assert_eq!(hides.get(), 0);
    vcx.simulate_keystrokes("escape");
    vcx.run_until_parked();
    assert_eq!(hides.get(), 1);
}

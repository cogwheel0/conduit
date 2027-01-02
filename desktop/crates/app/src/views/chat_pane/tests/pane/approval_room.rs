//! The cards that ask something over the main window's message box.

use super::*;
use conduit_components::theme::{ConduitTheme, Density, DesignPrefs, Metrics, install};
use conduit_components::views::shell::header;
use conduit_protocol::{UiRequest, UiRequestKind};

fn approval(id: &str, summary: String) -> UiRequest {
    serde_json::from_value(serde_json::json!({
        "requestId": id,
        "kind": UiRequestKind::HermesDecision,
        "messageCode": "hermes.approval",
        "messageArgs": {"summary": summary},
        "detail": {"choices": ["once", "session", "always", "deny"]},
        "defaultChoice": "deny",
    }))
    .unwrap()
}

fn settle(vcx: &mut VisualTestContext) {
    for _ in 0..40 {
        vcx.run_until_parked();
        vcx.executor()
            .advance_clock(std::time::Duration::from_micros(16_667));
        vcx.update(|window, cx| {
            window.simulate_next_frame(cx);
            window.refresh();
            window.draw(cx).clear(cx)
        });
    }
    vcx.run_until_parked();
}

/// However long a command is, its card begins under the header with its buttons over the
/// message box: in the least window, its sidebar shown, at both text sizes, in a new chat
/// and an open one. A short one takes no more than it needs.
#[gpui_kit::test]
fn a_long_command_scrolls_between_the_header_and_its_buttons(cx: &mut TestAppContext) {
    let (daemon, stores, _pane, vcx) = bench(cx);
    daemon.returns::<methods::ChatsGet>(chat_a(serde_json::json!([
        {"id": "u0", "role": "user", "content": "Back up the tide tables.", "timestampMs": 1},
        {"id": "a0", "role": "assistant", "content": "On it.", "timestampMs": 2, "model": "k",
            "blocks": [{"kind": "text", "markdown": "On it."}]},
    ])));
    let (_, least) = conduit_components::window::MAIN_WINDOW_MIN;
    vcx.simulate_resize(gpui_kit::size(gpui_kit::px(444.), gpui_kit::px(least)));
    let long = "rsync -a harbour/tides/ backup/tides/ && ".repeat(120);
    for open in [false, true] {
        if open {
            stores.navigation.update(vcx, |n, cx| n.open("chat-a", cx));
        }
        for density in [Density::Standard, Density::Comfortable] {
            vcx.update(|_, cx| {
                let prefs = DesignPrefs {
                    density,
                    ..DesignPrefs::default()
                };
                install(
                    ConduitTheme::new("conduit", false, prefs, gpui_kit::black()),
                    cx,
                )
            });
            let what = format!("open {open}, {density:?}");
            let mut heights = vec![];
            for (id, summary) in [("short", "ls".to_string()), ("long", long.clone())] {
                let request = approval(id, summary);
                (stores.ui_requests).update(vcx, |u, cx| u.on_request(request, cx));
                settle(vcx);
                let card = vcx.debug_bounds("approval-card").expect("card");
                let buttons = vcx.debug_bounds("approval-buttons").expect("buttons");
                let message_box = vcx.debug_bounds("composer-capsule").expect("box");
                let header = header::height_for(&Metrics::for_density(density));
                let edges = [
                    gpui_kit::px(header),
                    card.top(),
                    buttons.top(),
                    buttons.bottom(),
                    card.bottom(),
                    message_box.top(),
                ];
                assert!(edges.is_sorted(), "{what}, {id}: {edges:?}");
                heights.push(card.size.height);
                (stores.ui_requests).update(vcx, |u, cx| u.on_settled(id, cx));
                settle(vcx);
            }
            assert!(
                heights[0] + gpui_kit::px(40.) < heights[1],
                "{what}: {heights:?}"
            );
        }
    }
}

/// Open WebUI's question, its options too many for the window: the same, and while a
/// long command waits with it, both keep their buttons.
#[gpui_kit::test]
fn a_question_with_many_options_shares_the_room_with_a_command(cx: &mut TestAppContext) {
    let (daemon, stores, pane, vcx) = bench(cx);
    daemon.returns::<methods::ChatsGet>(chat_a(serde_json::json!([
        {"id": "u0", "role": "user", "content": "Which harbour?", "timestampMs": 1},
    ])));
    let options: Vec<_> = (0..20)
        .map(|i| serde_json::json!({"label": format!("Harbour {i}"), "description": "Calm"}))
        .collect();
    let question = serde_json::json!({
        "id": "live:1", "chatId": "chat-a", "kind": "askUser",
        "questions": [{"id": "q", "header": "Harbour",
            "question": "Read the tide tables of every harbour. ".repeat(30),
            "options": options, "allowOther": true}],
    });
    let (_, least) = conduit_components::window::MAIN_WINDOW_MIN;
    vcx.simulate_resize(gpui_kit::size(gpui_kit::px(444.), gpui_kit::px(least)));
    daemon.on::<methods::ChatPromptsGet>(move |_| {
        Ok(serde_json::json!({"chatId": "chat-a", "prompt": question}))
    });
    (stores.navigation).update(vcx, |n, cx| n.open("chat-a", cx));
    settle(vcx);
    let header = gpui_kit::px(header::height_for(&Metrics::for_density(Density::Standard)));
    let message_box = vcx.debug_bounds("composer-capsule").expect("box").top();
    let card = vcx.debug_bounds("approval-card").expect("question");
    let buttons = vcx.debug_bounds("approval-buttons").expect("buttons");
    let edges = [
        header,
        card.top(),
        buttons.top(),
        card.bottom(),
        message_box,
    ];
    assert!(edges.is_sorted(), "the question alone: {edges:?}");

    let command = approval(
        "long",
        "rsync -a harbour/tides/ backup/tides/ && ".repeat(120),
    );
    (stores.ui_requests).update(vcx, |u, cx| u.on_request(command, cx));
    settle(vcx);
    let (request, question) = pane.read_with(vcx, |p, _| p.card_room.cards());
    let top = f32::from(message_box) - request - question;
    assert!(request > 100. && question > 100., "{request}, {question}");
    assert!(top >= f32::from(header), "both: {top}");
}

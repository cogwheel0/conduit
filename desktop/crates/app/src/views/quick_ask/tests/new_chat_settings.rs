//! New Chat starts with no settings of the exchange before it.

use serde_json::json;

use super::*;

/// An effort picked before New Chat went with that exchange, saved by then or
/// answered after the click: the next one neither has it nor hears of it.
#[gpui_kit::test]
fn an_effort_picked_before_new_chat_stays_behind(cx: &mut TestAppContext) {
    for (held, refused) in [(false, false), (true, false), (true, true)] {
        let (daemon, _stores, view, vcx, _temp) = bench(cx);
        daemon.on::<methods::ModelsOptions>(|params| {
            let effort = params["draft"]["reasoning_effort"].as_str();
            Ok(json!({
                "modelId": "k",
                "reasoning": {"current": effort.unwrap_or("automatic")},
            }))
        });
        daemon.on::<methods::ModelsSetReasoningEffort>(move |params| {
            if refused {
                return Err(conduit_daemon::protocol::error("rpc.timeout", "slow"));
            }
            Ok(json!({
                "modelId": "k", "reasoning": {"current": params["effort"]},
                "draft": {"reasoning_effort": params["effort"]},
            }))
        });
        let store = view.read_with(vcx, |v, _| v.composer_store.clone());
        store.update(vcx, |s, cx| s.refresh_models(cx));
        vcx.run_until_parked();
        let answer = held.then(|| daemon.hold::<methods::ModelsSetReasoningEffort>());
        store.update(vcx, |s, cx| s.set_reasoning_effort("high", cx));
        vcx.run_until_parked();
        view.update_in(vcx, |v, window, cx| v.new_chat(window, cx));
        vcx.run_until_parked();
        if let Some(answer) = answer {
            answer.release();
            vcx.run_until_parked();
        }
        let case = format!("held {held} refused {refused}");
        view.read_with(vcx, |v, _| assert_eq!(v.notice, None, "{case}"));
        store.read_with(vcx, |s, _| {
            assert!(s.draft_params().is_null(), "{case}");
            let shown = &s.answered_model_options().unwrap().reasoning.current;
            assert_eq!(shown, "automatic", "{case}");
        });
        view.update_in(vcx, |v, window, cx| {
            v.send_text("High water?".into(), vec![], window, cx)
        });
        vcx.run_until_parked();
        let sent = daemon.calls::<methods::TurnsSend>();
        assert!(sent[0]["chatParams"].is_null(), "{case}: {}", sent[0]);
    }
}

/// The panel's first new chat asks the server for its default model, as one after New
/// Chat does. Coming back to the panel asks nothing.
#[gpui_kit::test]
fn each_new_chat_asks_for_the_servers_default_once(cx: &mut TestAppContext) {
    let (daemon, _stores, view, vcx, _temp) = bench(cx);
    let asked = |vcx: &mut VisualTestContext| {
        vcx.run_until_parked();
        let all = daemon.calls::<methods::ModelsRefresh>();
        all.iter().filter(|a| a["newChat"] == true).count()
    };
    assert_eq!(asked(vcx), 1);
    view.update_in(vcx, |v, window, cx| {
        v.set_shown(false, cx);
        v.set_shown(true, cx);
        v.focus_composer(window, cx);
    });
    assert_eq!(asked(vcx), 1);
    view.update_in(vcx, |v, window, cx| v.new_chat(window, cx));
    assert_eq!(asked(vcx), 2);
}

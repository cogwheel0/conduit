//! Quick Ask in a temporary chat a Direct model answered in, asked a model of
//! the account's.

use super::*;
use crate::shell::sheet::HeldAnswers;

/// `turns.send` as the daemon answers it: refused until it carries the yes.
fn unless_agreed(p: &serde_json::Value) -> Result<serde_json::Value, conduit_daemon::RpcError> {
    if p["earlierMessages"] == "up-to-m4" {
        return Ok(serde_json::json!({
            "chatId": "local:accounts", "userMessageId": "m5", "assistantMessageId": "a5"
        }));
    }
    let mut e = conduit_daemon::protocol::error("conflict", "not sent yet");
    e.args = [
        ("reason", "earlierMessagesNotSent"),
        ("agreement", "up-to-m4"),
    ]
    .map(|(k, v)| (k.to_string(), v.to_string()))
    .into();
    Err(e)
}

/// It asks as the main window does: a no gives the words back and says
/// nothing more, a yes sends them with the agreement.
#[gpui_kit::test]
fn earlier_messages_go_to_the_account_only_after_a_yes(cx: &mut TestAppContext) {
    let (daemon, _stores, view, vcx, _temp) = bench(cx);
    daemon.on::<methods::TurnsSend>(unless_agreed);
    view.update_in(vcx, |v, window, cx| {
        v.open_chat("local:kept-here".into(), window, cx);
    });
    vcx.run_until_parked();
    vcx.update(|_, cx| cx.set_global(HeldAnswers::default()));
    for (yes, left, sends) in [(false, "Which tide next?", 1), (true, "", 3)] {
        view.update_in(vcx, |v, window, cx| {
            v.composer.update(cx, |c, cx| c.set_text("", window, cx));
            v.send_text("Which tide next?".into(), vec![], window, cx);
            v.notice = None;
        });
        vcx.run_until_parked();
        let mut asked = vcx.update(|_, cx| std::mem::take(&mut cx.global_mut::<HeldAnswers>().0));
        assert_eq!(asked.len(), 1, "questions up");
        let _ = asked.remove(0).send(yes);
        vcx.run_until_parked();
        view.read_with(vcx, |v, cx| {
            assert_eq!(v.composer.read(cx).text(cx), left);
            assert_eq!(v.notice, None);
        });
        assert_eq!(daemon.calls::<methods::TurnsSend>().len(), sends);
    }
}

/// A suggested follow-up asks as well, and sends no agreement before a yes.
#[gpui_kit::test]
fn a_follow_up_goes_to_the_account_only_after_a_yes(cx: &mut TestAppContext) {
    let (daemon, _stores, view, vcx, _temp) = bench(cx);
    daemon.on::<methods::TurnsSend>(unless_agreed);
    view.update_in(vcx, |v, window, cx| {
        v.open_chat("local:kept-here".into(), window, cx);
        v.composer
            .update(cx, |c, cx| c.set_text("My own words", window, cx));
    });
    vcx.run_until_parked();
    vcx.update(|_, cx| cx.set_global(HeldAnswers::default()));
    for (yes, agreed) in [(false, vec![false]), (true, vec![false, false, true])] {
        view.update_in(vcx, |v, window, cx| {
            v.send_suggestion("And at night?".into(), window, cx)
        });
        vcx.run_until_parked();
        let mut asked = vcx.update(|_, cx| std::mem::take(&mut cx.global_mut::<HeldAnswers>().0));
        assert_eq!(asked.len(), 1, "questions up");
        let _ = asked.remove(0).send(yes);
        vcx.run_until_parked();
        let sent = daemon.calls::<methods::TurnsSend>();
        let told: Vec<_> = sent
            .iter()
            .map(|c| c["earlierMessages"].is_string())
            .collect();
        assert_eq!(told, agreed);
        view.read_with(vcx, |v, cx| {
            assert_eq!(v.composer.read(cx).text(cx), "My own words");
        });
    }
}

/// One clicked before the list of models is here waits in an empty composer,
/// and leaves one in use as it is.
#[gpui_kit::test]
fn a_follow_up_without_a_model_list_leaves_a_composer_in_use(cx: &mut TestAppContext) {
    let (daemon, _stores, view, vcx, _temp) = bench(cx);
    daemon.on::<methods::ModelsList>(|_| {
        Err(conduit_daemon::protocol::error(
            "rpc.serverError",
            "the models could not be read",
        ))
    });
    view.update_in(vcx, |v, window, cx| {
        v.open_chat("chat-q".into(), window, cx)
    });
    vcx.run_until_parked();
    for (typed, file, left) in [
        ("My own words", false, "My own words"),
        ("", true, ""),
        ("", false, "And at night?"),
    ] {
        view.update_in(vcx, |v, window, cx| {
            v.composer_store.update(cx, |c, _| {
                c.attachments = file.then(|| uploaded("beds.pdf")).into_iter().collect();
            });
            v.composer.update(cx, |c, cx| c.set_text(typed, window, cx));
        });
        let asked = daemon.calls::<methods::ModelsList>().len();
        view.update_in(vcx, |v, window, cx| {
            v.send_suggestion("And at night?".into(), window, cx)
        });
        vcx.run_until_parked();
        view.read_with(vcx, |v, cx| {
            assert_eq!(v.composer.read(cx).text(cx), left, "{typed:?}, file {file}");
        });
        assert!(daemon.calls::<methods::ModelsList>().len() > asked);
    }
    assert!(daemon.calls::<methods::TurnsSend>().is_empty());
}

/// An answer asked for again asks as well.
#[gpui_kit::test]
fn an_answer_is_asked_for_again_only_after_a_yes(cx: &mut TestAppContext) {
    let (daemon, _stores, view, vcx, _temp) = bench(cx);
    daemon.on::<methods::TurnsRegenerate>(unless_agreed);
    daemon.on::<methods::ChatsGet>(|p| {
        Ok(serde_json::json!({"chat": {
            "summary": {"id": p["id"], "title": "Tides", "updatedAtMs": 1},
            "temporary": true,
        }}))
    });
    let store = view.update_in(vcx, |v, window, cx| {
        v.open_chat("local:kept-here".into(), window, cx)
    });
    vcx.run_until_parked();
    vcx.update(|_, cx| cx.set_global(HeldAnswers::default()));
    for (yes, asks) in [(false, 1), (true, 3)] {
        store.update(vcx, |s, cx| s.regenerate("a1", None, cx));
        vcx.run_until_parked();
        let mut asked = vcx.update(|_, cx| std::mem::take(&mut cx.global_mut::<HeldAnswers>().0));
        assert_eq!(asked.len(), 1, "questions up");
        let _ = asked.remove(0).send(yes);
        vcx.run_until_parked();
        assert_eq!(daemon.calls::<methods::TurnsRegenerate>().len(), asks);
        view.read_with(vcx, |v, _| assert_eq!(v.notice, None));
    }
}

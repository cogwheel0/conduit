//! Quick Ask in a temporary chat a Direct model answered in, asked a model of
//! the account's.

use super::*;
use crate::shell::sheet::HeldAnswers;

/// It asks as the main window does: a no gives the words back and says
/// nothing more, a yes sends them with the agreement.
#[gpui_kit::test]
fn earlier_messages_go_to_the_account_only_after_a_yes(cx: &mut TestAppContext) {
    let (daemon, _stores, view, vcx, _temp) = bench(cx);
    daemon.on::<methods::TurnsSend>(|p| {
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
    });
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

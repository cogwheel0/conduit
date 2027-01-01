//! Stop while a question is asked again, before the daemon has said that it is.

use super::*;

/// Hermes can take seconds to tell its history, and gets nothing of a question that
/// is stopped until then. In any other chat the daemon takes it at once.
#[gpui_kit::test]
fn a_stop_goes_out_at_once_in_a_hermes_chat(cx: &mut TestAppContext) {
    for (id, edits, at_once) in [
        ("local:hermes_s1", false, 1),
        ("local:hermes_s1", true, 1),
        ("c1", false, 0),
        ("c1", true, 0),
    ] {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::ChatsGet>(chat(
            id,
            vec![
                message("u1", "user", "Low?"),
                message("a1", "assistant", "At six."),
            ],
        ));
        daemon.returns::<methods::TurnsStop>(StoppedResult { stopped: true });
        let stopped = || {
            let mut error = conduit_daemon::protocol::error("resource.conflict", "stopped");
            error.args.insert("reason".into(), "stopped".into());
            Err(error)
        };
        daemon.once::<methods::TurnsEdit>(stopped());
        daemon.once::<methods::TurnsRegenerate>(stopped());
        let (store, _) = open(&daemon, id, cx);
        let edit = daemon.hold::<methods::TurnsEdit>();
        let again = daemon.hold::<methods::TurnsRegenerate>();
        store.update(cx, |s, cx| {
            if edits {
                s.edit("u1", "High?".into(), cx);
            } else {
                s.regenerate("a1", None, cx);
            }
            s.stop(cx);
        });
        cx.run_until_parked();
        assert_eq!(
            daemon.calls::<methods::TurnsStop>().len(),
            at_once,
            "{id} {edits}"
        );
        edit.release();
        again.release();
        cx.run_until_parked();
        // Refused: there is nothing left to stop, and the old turn is there.
        assert_eq!(daemon.calls::<methods::TurnsStop>().len(), at_once);
        assert_eq!(keys(&store, cx), vec!["u1", "a1"]);
        assert!(!store.read_with(cx, |s, _| s.is_streaming()));
    }
}

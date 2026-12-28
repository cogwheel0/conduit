//! Whose Auto-Send sends a finished dictation.

use super::*;

/// The Open WebUI account's switch counts only where the core says so for the
/// model the message goes to (an `@` one's own), this computer's everywhere
/// else, and neither while the core has not said, nor while it is asked again
/// and gives no answer.
#[gpui_kit::test]
fn a_dictation_is_sent_by_the_switch_of_its_own_chat(cx: &mut TestAppContext) {
    use conduit_protocol::methods;

    // What the core says for the model shown, and for the one named with `@`.
    let (account, here, unknown) = (Some(true), Some(false), None);
    for (shown, named, account_on, here_on, asked_again, sent) in [
        (account, None, true, false, false, 1),
        (account, None, false, true, false, 0),
        (here, None, true, false, false, 0),
        (here, None, false, true, false, 1),
        (unknown, None, true, true, false, 0),
        (account, Some(here), true, false, false, 0),
        (account, Some(here), false, true, false, 1),
        (here, Some(account), true, false, false, 1),
        (account, Some(unknown), true, true, false, 0),
        (account, None, true, true, true, 0),
        (here, None, true, true, true, 0),
    ] {
        let daemon = FakeDaemon::new();
        let away = std::sync::Arc::new(std::sync::atomic::AtomicBool::new(false));
        let gone = away.clone();
        daemon.on::<methods::ComposerOptions>(move |p| {
            if gone.load(std::sync::atomic::Ordering::SeqCst) {
                return Err(conduit_daemon::RpcError::new(
                    conduit_protocol::ErrorCode::ConnectionFailed,
                ));
            }
            let by_account = if p["modelId"] == "named" {
                named.flatten()
            } else {
                shown
            };
            Ok(serde_json::json!({
                "accountAutoSend": by_account,
                "attachmentRoute": {"destination": "openWebUi"},
            }))
        });
        daemon.returns::<methods::SettingsInterface>(conduit_protocol::InterfaceSettingsDto {
            available: true,
            speech_auto_send: account_on,
            ..Default::default()
        });
        daemon.returns::<methods::SettingsGet>(conduit_protocol::AppSettingsDto {
            voice_auto_send_final: here_on,
            ..crate::stores::app_settings::desktop_defaults()
        });
        let rpc = daemon.rpc();
        let (view, cx, seen) = composer_on(daemon, cx);
        let temp = crate::temp_dir_for_test();
        let scratch = temp.path().to_path_buf();
        cx.update(|_, cx| {
            let stores = crate::stores::Stores::for_test(rpc.clone(), &scratch, cx);
            stores.interface.update(cx, |s, cx| s.refresh(cx));
            stores.app_settings.update(cx, |s, cx| s.refresh(cx));
            crate::install_state_for_test(stores, cx);
        });
        if named.is_some() {
            let model = serde_json::json!({"id": "named", "name": "Merlin"});
            view.update(cx, |c, cx| {
                c.composer.update(cx, |s, cx| {
                    s.set_mention(Some(serde_json::from_value(model).unwrap()), cx)
                })
            });
        }
        cx.run_until_parked();
        if asked_again {
            away.store(true, std::sync::atomic::Ordering::SeqCst);
            view.update(cx, |c, cx| {
                c.composer.update(cx, |s, cx| s.refresh_options(cx))
            });
            cx.run_until_parked();
        }
        let dictation = cx.new(|_| DictationStore::new(rpc.clone(), None));
        cx.update(|window, cx| {
            view.update(cx, |c, cx| {
                c.set_dictation(dictation.clone(), window, cx);
                c.dictation_base = Some(c.text(cx));
            })
        });
        for event in [
            DictationEvent::Text {
                text: "water the beans".into(),
                done: true,
            },
            DictationEvent::Ended { restore: false },
        ] {
            dictation.update(cx, |_, cx| cx.emit(event));
            cx.run_until_parked();
        }
        let submitted = seen
            .borrow()
            .iter()
            .filter(|e| matches!(e, ChatComposerEvent::Submit { .. }))
            .count();
        assert_eq!(
            submitted, sent,
            "shown {shown:?}, named {named:?}, account {account_on}, here {here_on}, \
             asked again {asked_again}"
        );
        let left = if sent == 1 { "" } else { "water the beans" };
        assert_eq!(value(&view, cx), left);
    }
}

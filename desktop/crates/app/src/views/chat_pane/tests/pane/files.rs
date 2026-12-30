//! A message's files in the pane: what holds a send, what is said
//! about a file, and what a failed send gives back.

use super::*;

/// Review round 1 (4868353826): a send holds while a file is shown
/// failed: nothing goes, the file and the text stay, and a notice
/// says why. Review (4880887173): so too for a file held on this Mac
/// with a comparison chosen, which the comparison's own refusal does
/// not reach.
#[gpui_kit::test]
fn a_send_holds_while_a_file_is_shown_failed(cx: &mut TestAppContext) {
    let (daemon, stores, pane, vcx) = bench(cx);
    let mut failed = Attachment::held_for_test(1, "plan.pdf", "direct-local:held-1");
    failed.state = crate::stores::composer::UploadState::Failed {
        error: "refused".into(),
        retry: false,
    };
    let owl: conduit_protocol::ModelSummary =
        serde_json::from_value(serde_json::json!({"id": "owl", "name": "Owl"})).unwrap();
    pane.update_in(vcx, |p, window, cx| {
        p.composer_store.update(cx, |c, cx| {
            c.attachments.push(failed);
            c.toggle_compare_with(owl, cx);
        });
        p.send_text("And the tests?".into(), vec![], window, cx);
    });
    vcx.run_until_parked();
    assert!(daemon.calls::<methods::TurnsSend>().is_empty(), "sent");
    assert_eq!(attachment_names(&pane, vcx), vec!["plan.pdf".to_string()]);
    pane.read_with(vcx, |p, cx| {
        assert_eq!(p.composer.read(cx).text(cx), "And the tests?");
        let why = crate::l10n::ActiveL10n::l10n(cx).desktop_send_blocked_by_failed_attachment();
        assert!(
            stores
                .toasts
                .read(cx)
                .toasts
                .iter()
                .any(|t| t.message == why),
            "no notice"
        );
    });
}

/// A suggested follow-up sends its words alone, to the chat's model with its
/// tools: the composer's text, files (a failed one too), context, knowledge, `@`
/// model and comparison wait for the person's own message.
#[gpui_kit::test]
fn a_suggested_follow_up_takes_nothing_from_the_composer(cx: &mut TestAppContext) {
    let (daemon, stores, pane, vcx) = bench(cx);
    let model = |id: &str| serde_json::json!({"id": id, "name": id});
    let list = serde_json::json!({"models": [model("k"), model("owl")], "selectedId": "k"});
    daemon.on::<methods::ModelsList>(move |_| Ok(list.clone()));
    stores.navigation.update(vcx, |n, cx| n.open("c1", cx));
    vcx.run_until_parked();
    let mut failed = uploaded("plan.pdf");
    failed.state = crate::stores::composer::UploadState::Failed {
        error: "refused".into(),
        retry: false,
    };
    let owl: conduit_protocol::ModelSummary = serde_json::from_value(model("owl")).unwrap();
    let knowledge = serde_json::from_value(serde_json::json!({"id": "kb", "name": "Beds"}));
    let context = serde_json::from_value(serde_json::json!({
        "id": "n1", "kind": "note", "name": "Seed order"
    }));
    pane.update_in(vcx, |p, window, cx| {
        p.composer_store.update(cx, |c, cx| {
            c.attachments.extend([uploaded("beds.pdf"), failed]);
            c.knowledge.push(knowledge.unwrap());
            c.context.push(context.unwrap());
            c.tool_ids.insert("weather".into());
            c.mention = Some(owl.clone());
            c.toggle_compare_with(owl, cx);
        });
        p.composer
            .update(cx, |c, cx| c.set_text("My own words", window, cx));
    });
    let held = |vcx: &mut VisualTestContext| {
        pane.read_with(vcx, |p, cx| {
            let c = p.composer_store.read(cx);
            (
                c.attachments.len(),
                c.knowledge.len(),
                c.context.len(),
                c.compare_with.len(),
                c.mention.is_some(),
                p.composer.read(cx).text(cx),
            )
        })
    };
    let before = held(vcx);
    assert_eq!(before, (2, 1, 1, 1, true, "My own words".to_string()));

    // Not answered here, so refused: that leaves the composer alone, too.
    let sink = crate::views::chat::rows::RowSink::Pane(pane.downgrade());
    vcx.update(|window, cx| sink.send("And the tests?".into(), window, cx));
    vcx.run_until_parked();
    let sent = daemon.calls::<methods::TurnsSend>();
    assert_eq!(sent.len(), 1, "not sent");
    assert_eq!(sent[0]["text"], "And the tests?");
    assert_eq!(sent[0]["model"], "k");
    assert_eq!(sent[0]["toolIds"], serde_json::json!(["weather"]));
    for taken in [
        "fileIds",
        "knowledge",
        "context",
        "compareModels",
        "mentions",
    ] {
        let value = &sent[0][taken];
        assert!(
            value.is_null() || value == &serde_json::json!([]),
            "{taken}: {value}"
        );
    }
    assert_eq!(held(vcx), before);
}

/// A follow-up clicked before the chat's list of models is here isn't sent. It
/// waits in an empty composer; one in use stays as it is, and the suggestion is
/// there to click again.
#[gpui_kit::test]
fn a_follow_up_without_a_model_list_leaves_a_composer_in_use(cx: &mut TestAppContext) {
    let (daemon, stores, pane, vcx) = bench(cx);
    daemon.on::<methods::ModelsList>(|_| {
        Err(conduit_daemon::protocol::error(
            "rpc.serverError",
            "the models could not be read",
        ))
    });
    stores.navigation.update(vcx, |n, cx| n.open("c1", cx));
    vcx.run_until_parked();
    let sink = crate::views::chat::rows::RowSink::Pane(pane.downgrade());
    for (typed, file, left) in [
        ("My own words", false, "My own words"),
        ("", true, ""),
        ("", false, "And the tests?"),
    ] {
        pane.update_in(vcx, |p, window, cx| {
            p.composer_store.update(cx, |c, _| {
                c.attachments = file.then(|| uploaded("beds.pdf")).into_iter().collect();
            });
            p.composer.update(cx, |c, cx| c.set_text(typed, window, cx));
        });
        let asked = daemon.calls::<methods::ModelsList>().len();
        vcx.update(|window, cx| sink.send("And the tests?".into(), window, cx));
        vcx.run_until_parked();
        assert_eq!(
            composer_text(&pane, vcx),
            left,
            "typed {typed:?}, file {file}"
        );
        assert!(daemon.calls::<methods::ModelsList>().len() > asked);
    }
    assert!(daemon.calls::<methods::TurnsSend>().is_empty());
}

/// Words for a running Hermes turn stay in the box with their file, and are
/// said to, whichever way they were to go; without a file they go.
#[gpui_kit::test]
fn a_hermes_turn_is_handed_no_words_without_their_file(cx: &mut TestAppContext) {
    use crate::stores::chat::BusyMode;
    for mode in [BusyMode::Next, BusyMode::Steer, BusyMode::Redirect] {
        let (daemon, stores, pane, vcx) = bench(cx);
        daemon.returns::<methods::TurnsSteer>(conduit_protocol::SteerResult {
            accepted: true,
            uncertain: false,
        });
        stores.navigation.update(vcx, |n, cx| n.open("chat-a", cx));
        vcx.run_until_parked();
        let words = "What does the file say?";
        let file = Attachment::held_for_test(1, "tides.txt", "hermes-local:held-1");
        pane.update_in(vcx, |p, window, cx| {
            p.composer_store.update(cx, |c, _| c.attachments.push(file));
            p.steer_text(words.into(), vec![], mode, window, cx);
        });
        vcx.run_until_parked();
        assert!(daemon.calls::<methods::TurnsSteer>().is_empty(), "{mode:?}");
        assert_eq!(attachment_names(&pane, vcx), ["tides.txt".to_string()]);
        pane.read_with(vcx, |p, cx| {
            assert_eq!(p.composer.read(cx).text(cx), words);
            let why = crate::l10n::ActiveL10n::l10n(cx).chat_data_controls_response_running();
            let toasts = &stores.toasts.read(cx).toasts;
            assert!(toasts.iter().any(|t| t.message == why), "no notice");
        });
        pane.update_in(vcx, |p, window, cx| {
            p.composer_store
                .update(cx, |c, cx| c.remove_attachment(1, cx));
            p.steer_text(words.into(), vec![], mode, window, cx);
        });
        vcx.run_until_parked();
        assert_eq!(daemon.calls::<methods::TurnsSteer>().len(), 1, "{mode:?}");
    }
}

/// `/steer` and `/queue` hand on no words without the file in the box, either:
/// the command stays as it was typed.
#[gpui_kit::test]
fn a_hermes_command_hands_on_no_words_without_their_file(cx: &mut TestAppContext) {
    for command in ["steer", "queue"] {
        let (daemon, stores, pane, vcx) = bench(cx);
        daemon.on::<methods::HermesCatalog>(|_| {
            Ok(serde_json::json!({"commands": [
                {"name": "steer", "action": "steer"},
                {"name": "queue", "action": "queue"},
            ]}))
        });
        daemon.returns::<methods::TurnsSteer>(conduit_protocol::SteerResult {
            accepted: true,
            uncertain: false,
        });
        daemon.returns::<methods::TurnsSend>(
            serde_json::from_value(serde_json::json!({
                "chatId": "local:hermes_s1", "userMessageId": "m", "assistantMessageId": "a",
            }))
            .unwrap(),
        );
        stores
            .navigation
            .update(vcx, |n, cx| n.open("local:hermes_s1", cx));
        vcx.run_until_parked();
        pane.update_in(vcx, |p, window, cx| {
            p.send_text("Read the notes".into(), vec![], window, cx)
        });
        vcx.run_until_parked();
        let typed = format!("/{command} What does the file say?");
        let file = Attachment::held_for_test(1, "tides.txt", "hermes-local:held-1");
        pane.update_in(vcx, |p, window, cx| {
            let chat = p.chat.as_ref().expect("the chat");
            assert!(chat.store.read(cx).is_streaming(), "no turn runs");
            p.composer_store.update(cx, |c, _| c.attachments.push(file));
            p.send_text(typed.clone(), vec![], window, cx);
        });
        vcx.run_until_parked();
        assert!(daemon.calls::<methods::TurnsSteer>().is_empty());
        assert_eq!(daemon.calls::<methods::TurnsSend>().len(), 1, "{command}");
        assert_eq!(attachment_names(&pane, vcx), ["tides.txt".to_string()]);
        pane.read_with(vcx, |p, cx| {
            assert_eq!(p.composer.read(cx).text(cx), typed);
            let why = crate::l10n::ActiveL10n::l10n(cx).chat_data_controls_response_running();
            let toasts = &stores.toasts.read(cx).toasts;
            assert!(
                toasts.iter().any(|t| t.message == why),
                "{command}: no notice"
            );
        });
        pane.update_in(vcx, |p, window, cx| {
            p.composer_store
                .update(cx, |c, cx| c.remove_attachment(1, cx));
            p.send_text(typed.clone(), vec![], window, cx);
        });
        vcx.run_until_parked();
        let handed = daemon.calls::<methods::TurnsSteer>();
        assert_eq!(handed.len(), 1, "{command}");
        assert_eq!(handed[0]["text"], "What does the file say?");
    }
}

/// Review (4875553449, 4877531528): a notice is about one chip, not
/// a file name: two files named alike keep their own, the same
/// words about each show twice, and each goes with its chip.
#[gpui_kit::test]
fn a_files_notice_is_its_chips_and_goes_with_it(cx: &mut TestAppContext) {
    let (_daemon, stores, pane, vcx) = bench(cx);
    use crate::stores::composer::ComposerEvent;
    let refused = |id: u64| ComposerEvent::DirectFileRefused {
        id,
        name: "scan.png".into(),
        reason: "imagesTooLarge".into(),
        limit: None,
    };
    pane.update(vcx, |p, cx| {
        p.composer_store.update(cx, |_, cx| {
            cx.emit(ComposerEvent::DirectFileRefused {
                id: 1,
                name: "scan.png".into(),
                reason: "noImages".into(),
                limit: None,
            });
            cx.emit(refused(2));
            cx.emit(refused(1));
            cx.emit(ComposerEvent::VerdictUnavailable);
            cx.emit(ComposerEvent::VerdictUnavailable);
        })
    });
    let shown = |vcx: &mut VisualTestContext| {
        stores.toasts.read_with(vcx, |t, _| {
            t.toasts
                .iter()
                .map(|t| t.message.clone())
                .collect::<Vec<_>>()
        })
    };
    let l10n = crate::l10n::L10n::new("en");
    let too_large = l10n.desktop_direct_file_images_too_large();
    let waiting = l10n.desktop_files_verdict_unavailable();
    assert_eq!(
        shown(vcx),
        [too_large.clone(), too_large.clone(), waiting.clone()]
    );
    pane.update(vcx, |p, cx| {
        p.composer_store
            .update(cx, |_, cx| cx.emit(ComposerEvent::FileGone { id: 1 }))
    });
    assert_eq!(shown(vcx), [too_large, waiting]);
}

/// Review (4877531646): an open chat's send refused for one of its
/// files says so once, on that file's chip, not also as the send's
/// own failure; a refusal no chip here matches still says the send
/// failed.
#[gpui_kit::test]
fn an_open_chats_send_refused_for_a_file_says_so_once(cx: &mut TestAppContext) {
    for matched in [true, false] {
        let (daemon, stores, pane, vcx) = bench(cx);
        daemon.on::<methods::ComposerOptions>(|_| {
            Ok(serde_json::json!({"attachmentRoute": {"destination": "device"}}))
        });
        stores.navigation.update(vcx, |n, cx| n.open("c1", cx));
        vcx.run_until_parked();
        let named = if matched {
            "direct-local:held-7"
        } else {
            "direct-local:held-gone"
        };
        daemon.on::<methods::TurnsSend>(move |_| {
            let mut e = conduit_daemon::RpcError::new(conduit_protocol::ErrorCode::InvalidParams);
            e.args.insert("reason".into(), "imagesTooLarge".into());
            e.args.insert("fileId".into(), named.into());
            Err(e)
        });
        // Only what the send says (the bench's chat does not load).
        stores.toasts.update(vcx, |t, _| t.toasts.clear());
        pane.update_in(vcx, |p, window, cx| {
            p.composer_store.update(cx, |c, _| {
                c.hold_for_test(7, "Heron.png", "direct-local:held-7")
            });
            p.send_text("Look at this".into(), vec![], window, cx);
        });
        vcx.run_until_parked();
        let toasts: Vec<String> = stores.toasts.read_with(vcx, |t, _| {
            t.toasts.iter().map(|t| t.message.clone()).collect()
        });
        let l10n = crate::l10n::L10n::new("en");
        let want = if matched {
            l10n.desktop_direct_file_images_too_large()
        } else {
            crate::views::chat_pane::failure_text(
                crate::stores::chat::ChatAction::Send,
                Some("imagesTooLarge"),
                &l10n,
            )
        };
        assert_eq!(toasts, [want], "matched: {matched}");
    }
}

#[gpui_kit::test]
fn a_failed_first_send_keeps_its_files(cx: &mut TestAppContext) {
    let (daemon, _stores, pane, vcx) = bench(cx);
    daemon
        .on::<methods::TurnsSend>(|_| Err(conduit_daemon::protocol::error("rpc.timeout", "slow")));
    pane.update_in(vcx, |p, window, cx| {
        p.composer_store
            .update(cx, |c, _| c.attachments.push(uploaded("plan.pdf")));
        p.send_text("Read this".into(), vec![], window, cx);
    });
    assert!(
        attachment_names(&pane, vcx).is_empty(),
        "taken for the send"
    );
    vcx.run_until_parked();
    assert_eq!(attachment_names(&pane, vcx), vec!["plan.pdf".to_string()]);
}

/// S4b: the open chat deleted elsewhere: its message's files go, and the
/// daemon lets go of what it held for them.
#[gpui_kit::test]
fn a_chat_deleted_elsewhere_lets_its_messages_files_go(cx: &mut TestAppContext) {
    let (daemon, stores, pane, vcx) = bench(cx);
    daemon.on::<methods::ComposerOptions>(|_| {
        Ok(serde_json::json!({"attachmentRoute": {"destination": "device"}}))
    });
    stores.navigation.update(vcx, |n, cx| n.open("c1", cx));
    vcx.run_until_parked();
    pane.update(vcx, |p, cx| {
        p.composer_store.update(cx, |c, _| {
            c.hold_for_test(7, "Heron.png", "direct-local:held-7")
        })
    });
    daemon.on::<methods::ChatsGet>(|_| Ok(serde_json::json!({"chat": null})));
    pane.update(vcx, |p, cx| {
        if let Some(chat) = &p.chat {
            chat.store.update(cx, |s, cx| s.fetch(cx));
        }
    });
    vcx.run_until_parked();
    assert!(attachment_names(&pane, vcx).is_empty(), "its files stay");
    let released: Vec<_> = daemon
        .calls::<methods::FilesReleaseHeld>()
        .iter()
        .map(|c| c["ids"].clone())
        .collect();
    assert!(
        released.contains(&serde_json::json!(["direct-local:held-7"])),
        "{released:?}"
    );
}

/// Another account takes over while notices are up: those of the last one's message box
/// go with it, also of a file that isn't in the box shown. Others stay.
#[gpui_kit::test]
fn notices_of_the_message_box_go_with_their_account(cx: &mut TestAppContext) {
    use crate::stores::composer::ComposerEvent;
    let (_daemon, stores, pane, vcx) = bench(cx);
    let said = |vcx: &mut VisualTestContext| -> Vec<String> {
        stores.toasts.read_with(vcx, |t, _| {
            t.toasts.iter().map(|t| t.message.clone()).collect()
        })
    };
    pane.update(vcx, |p, cx| {
        p.composer_store.update(cx, |_, cx| {
            for (id, name) in [(Some(99), "Heron.png"), (None, "Tide table.txt")] {
                cx.emit(ComposerEvent::AttachmentFailed {
                    id,
                    name: name.into(),
                    https_only: None,
                    said: None,
                });
            }
        });
    });
    vcx.run_until_parked();
    stores.toasts.update(vcx, |t, cx| {
        t.show(conduit_protocol::NoticeLevel::Info, "Copied", cx)
    });
    let before = said(vcx);
    assert_eq!(before.len(), 3, "{before:?}");
    assert!(before[0].contains("Heron.png") && before[1].contains("Tide table.txt"));
    super::first_message::switch_account(&stores, vcx);
    assert_eq!(said(vcx), ["Copied"]);
}

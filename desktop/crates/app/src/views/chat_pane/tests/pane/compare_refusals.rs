//! A comparison the core refuses (`invalidParams` with `reason` and
//! `models`), and files held for a Hermes agent: the phone's words, the
//! draft and its comparison given back, and nothing sent again.

use super::*;

fn owl() -> conduit_protocol::ModelSummary {
    serde_json::from_value(serde_json::json!({"id": "owl", "name": "Owl"})).unwrap()
}

fn refusal(code: &str, args: &[(&str, &str)]) -> conduit_daemon::RpcError {
    let mut e = conduit_daemon::protocol::error(code, "refused");
    for (k, v) in args {
        e.args.insert((*k).into(), (*v).into());
    }
    e
}

/// Each refusal with the words the window should say. The bench's list
/// names `k` Kestrel; `owl` is not listed, and called what it was as it was
/// chosen.
fn cases(l10n: &crate::l10n::L10n) -> Vec<(conduit_daemon::RpcError, String)> {
    let compare = |reason: &str, models: &str| {
        refusal("invalidParams", &[("reason", reason), ("models", models)])
    };
    vec![
        // A Direct connection on Always, whose models can't be read.
        (
            refusal(
                "net.tailscaleNotConnected",
                &[("reason", "off"), ("routing", "always")],
            ),
            l10n.tailscale_always_not_connected(),
        ),
        (
            compare("unavailable", r#"["k"]"#),
            l10n.chat_compare_error_unavailable(),
        ),
        (
            refusal("invalidParams", &[("reason", "wrongModelCount")]),
            l10n.chat_compare_error_unavailable(),
        ),
        (
            compare("modelUnavailable", r#"["owl"]"#),
            l10n.chat_compare_error_model_unavailable("Owl", 1),
        ),
        (
            compare("visionUnsupported", r#"["k","owl"]"#),
            l10n.chat_compare_error_vision("Kestrel and Owl", 2),
        ),
        // An id may hold a comma.
        (
            compare("visionUnsupported", r#"["k,owl"]"#),
            l10n.chat_compare_error_vision("k,owl", 1),
        ),
        (
            compare("terminalConflict", r#"["k"]"#),
            l10n.chat_compare_error_terminal("Kestrel", 1),
        ),
        (
            compare("interpreterUnsupported", r#"["k"]"#),
            l10n.chat_compare_error_interpreter("Kestrel", 1),
        ),
        (
            refusal(
                "invalidParams",
                &[
                    ("reason", "settingsConflict"),
                    ("models", r#"["k"]"#),
                    ("source", "chatOverride"),
                ],
            ),
            l10n.chat_compare_error_effort_override("Kestrel", 1),
        ),
        (
            refusal(
                "invalidParams",
                &[
                    ("reason", "settingsConflict"),
                    ("models", r#"["k","owl"]"#),
                    ("source", "modelPicker"),
                ],
            ),
            l10n.chat_compare_error_effort_picker(),
        ),
        // No source said: the picker's words, as the phone reads it.
        (
            compare("settingsConflict", r#"["k","owl"]"#),
            l10n.chat_compare_error_effort_picker(),
        ),
        (
            refusal(
                "conflict",
                &[("reason", "hermesFiles"), ("refusal", "notAHermesModel")],
            ),
            l10n.hermes_files_only_for_hermes_models(),
        ),
        (
            refusal(
                "conflict",
                &[("reason", "hermesFiles"), ("refusal", "notItsOwnChat")],
            ),
            l10n.hermes_files_only_in_hermes_chats(),
        ),
        (
            refusal(
                "invalidParams",
                &[
                    ("reason", "fileRefused"),
                    ("refusal", "fileTooLarge"),
                    ("name", "tides.txt"),
                    ("limit", "8"),
                ],
            ),
            l10n.file_refusal_file_too_large("tides.txt", 8),
        ),
        (
            refusal(
                "invalidParams",
                &[("reason", "fileRefused"), ("refusal", "aLaterReason")],
            ),
            l10n.named_action_failed(&l10n.send()),
        ),
    ]
}

/// Sends "Compare the routes" with Owl chosen beside Kestrel, refused with
/// `e`, in `c1` or in a new chat; then what the window shows.
fn refused_send(
    e: conduit_daemon::RpcError,
    open_chat: bool,
    cx: &mut TestAppContext,
) -> (Vec<String>, String, Vec<String>, usize) {
    let (daemon, stores, pane, vcx) = bench(cx);
    if open_chat {
        stores.navigation.update(vcx, |n, cx| n.open("c1", cx));
        vcx.run_until_parked();
    }
    daemon.on::<methods::TurnsSend>(move |_| Err(e.clone()));
    // Only what the send says (the bench's chat does not load).
    stores.toasts.update(vcx, |t, _| t.toasts.clear());
    pane.update_in(vcx, |p, window, cx| {
        p.composer_store
            .update(cx, |c, cx| c.toggle_compare_with(owl(), cx));
        p.send_text("Compare the routes".into(), vec![], window, cx);
    });
    vcx.run_until_parked();
    let toasts = stores.toasts.read_with(vcx, |t, _| {
        t.toasts.iter().map(|t| t.message.clone()).collect()
    });
    // Long after: a refusal is not sent again.
    vcx.executor()
        .advance_clock(std::time::Duration::from_secs(120));
    vcx.run_until_parked();
    let (text, compared) = pane.read_with(vcx, |p, cx| {
        (
            p.composer.read(cx).text(cx),
            p.composer_store
                .read(cx)
                .compare_with
                .iter()
                .map(|m| m.id.clone())
                .collect(),
        )
    });
    (
        toasts,
        text,
        compared,
        daemon.calls::<methods::TurnsSend>().len(),
    )
}

#[gpui_kit::test]
fn an_open_chats_refused_comparison_says_why_in_the_phones_words(cx: &mut TestAppContext) {
    let l10n = crate::l10n::L10n::new("en");
    for (e, want) in cases(&l10n) {
        let reason = e.args.get("reason").cloned();
        let (toasts, text, compared, sends) = refused_send(e, true, cx);
        assert_eq!(sends, 1, "{reason:?}: sent once, and not again");
        assert_eq!(toasts, vec![want], "{reason:?}");
        assert_eq!(
            text, "Compare the routes",
            "{reason:?}: the draft came back"
        );
        assert_eq!(compared, vec!["owl"], "{reason:?}: the comparison stayed");
    }
}

#[gpui_kit::test]
fn a_new_chats_refused_comparison_says_why_in_the_phones_words(cx: &mut TestAppContext) {
    let l10n = crate::l10n::L10n::new("en");
    for (e, want) in cases(&l10n) {
        let reason = e.args.get("reason").cloned();
        let (toasts, text, compared, sends) = refused_send(e, false, cx);
        assert_eq!(sends, 1, "{reason:?}: sent once, and not again");
        assert_eq!(toasts, vec![want], "{reason:?}");
        assert_eq!(
            text, "Compare the routes",
            "{reason:?}: the draft came back"
        );
        assert_eq!(compared, vec!["owl"], "{reason:?}: the comparison stayed");
    }
}

/// A new chat's comparison refused: nothing was stored, so its folder and
/// its settings stay with the draft, and the next send carries them.
#[gpui_kit::test]
fn a_refused_new_chat_keeps_its_folder_and_settings(cx: &mut TestAppContext) {
    let (daemon, stores, pane, vcx) = bench(cx);
    stores
        .navigation
        .update(vcx, |n, cx| n.new_chat_in_folder("f-garden".into(), cx));
    vcx.run_until_parked();
    pane.update(vcx, |p, cx| {
        p.composer_store.update(cx, |c, cx| {
            c.set_draft_params(serde_json::json!({"temperature": 0.3}), cx)
        })
    });
    daemon.once::<methods::TurnsSend>(Err(refusal(
        "invalidParams",
        &[("reason", "visionUnsupported"), ("models", r#"["owl"]"#)],
    )));
    pane.update_in(vcx, |p, window, cx| {
        p.composer_store
            .update(cx, |c, cx| c.toggle_compare_with(owl(), cx));
        p.send_text("Compare the beds".into(), vec![], window, cx);
    });
    vcx.run_until_parked();
    // Sent again by the person, after the refusal.
    let held = daemon.hold::<methods::TurnsSend>();
    pane.update_in(vcx, |p, window, cx| {
        p.send_text("Compare the beds".into(), vec![], window, cx);
    });
    vcx.run_until_parked();
    drop(held);
    let calls = daemon.calls::<methods::TurnsSend>();
    assert_eq!(calls.len(), 2);
    for call in &calls {
        assert_eq!(call["folderId"], "f-garden", "{call}");
        assert_eq!(call["chatParams"]["temperature"], 0.3, "{call}");
    }
}

/// Regenerate stopped by a file says why, as a send does; any other action
/// that failed keeps its own words.
#[gpui_kit::test]
fn a_regenerate_a_file_stopped_says_why(cx: &mut TestAppContext) {
    use crate::stores::chat::ChatAction;
    let l10n = crate::l10n::L10n::new("en");
    let file = |args: &[(&str, &str)]| {
        let mut all = vec![("reason", "fileRefused")];
        all.extend_from_slice(args);
        refusal("invalidParams", &all)
    };
    let (_daemon, stores, pane, vcx) = bench(cx);
    stores.navigation.update(vcx, |n, cx| n.open("c1", cx));
    vcx.run_until_parked();
    for (action, e, want) in [
        (
            ChatAction::Regenerate,
            file(&[("refusal", "notRegenerated")]),
            l10n.file_refusal_not_regenerated(),
        ),
        (
            ChatAction::Regenerate,
            file(&[
                ("refusal", "tooManyPages"),
                ("name", "tides.pdf"),
                ("limit", "50"),
            ]),
            l10n.file_refusal_too_many_pages("tides.pdf", 50),
        ),
        (
            ChatAction::Regenerate,
            file(&[("refusal", "aLaterReason")]),
            l10n.named_action_failed(&l10n.regenerate()),
        ),
        // A model that is there, but not for this chat, is not gone.
        (
            ChatAction::Regenerate,
            refusal("unsupported", &[("reason", "modelCannotAnswer")]),
            l10n.chat_model_cannot_answer(),
        ),
        (
            ChatAction::Fork,
            refusal("conflict", &[("reason", "offline")]),
            l10n.chat_fork_offline(),
        ),
    ] {
        stores.toasts.update(vcx, |t, _| t.toasts.clear());
        let store = pane.read_with(vcx, |p, _| p.chat.as_ref().unwrap().store.clone());
        store.update(vcx, |s, cx| s.failed(action, &e, cx));
        vcx.run_until_parked();
        let said: Vec<_> = stores.toasts.read_with(vcx, |t, _| {
            t.toasts.iter().map(|t| t.message.clone()).collect()
        });
        assert_eq!(said, vec![want], "{action:?} {:?}", e.args);
    }
}

/// Branch in New Chat says when the server wasn't reached, for a chat of either
/// server, and tells that from a refusal.
#[gpui_kit::test]
fn a_branch_says_whether_the_server_was_reached(cx: &mut TestAppContext) {
    let l10n = crate::l10n::L10n::new("en");
    let (daemon, stores, pane, vcx) = bench(cx);
    stores.navigation.update(vcx, |n, cx| n.open("c1", cx));
    vcx.run_until_parked();
    for (code, reason, want) in [
        (
            "net.connectionFailed",
            None,
            l10n.desktop_couldnt_reach_server(),
        ),
        (
            "net.connectionFailed",
            Some("forkFailed"),
            l10n.desktop_couldnt_reach_server(),
        ),
        (
            "net.connectionFailed",
            Some("offline"),
            l10n.chat_fork_offline(),
        ),
        ("net.serverError", None, l10n.chat_fork_failed()),
        (
            "net.serverError",
            Some("forkFailed"),
            l10n.chat_fork_failed(),
        ),
    ] {
        let args: Vec<_> = reason.iter().map(|r| ("reason", *r)).collect();
        daemon.once::<methods::ChatsFork>(Err(refusal(code, &args)));
        stores.toasts.update(vcx, |t, _| t.toasts.clear());
        let store = pane.read_with(vcx, |p, _| p.chat.as_ref().unwrap().store.clone());
        store.update(vcx, |s, cx| s.fork("a1", cx)).detach();
        vcx.run_until_parked();
        let said: Vec<_> = stores.toasts.read_with(vcx, |t, _| {
            t.toasts.iter().map(|t| t.message.clone()).collect()
        });
        assert_eq!(said, [want], "{code} {reason:?}");
    }
}

/// What was asked of a chat and is answered once another account is in charge is
/// not told to that one. Without the change of account it is.
#[gpui_kit::test]
fn what_became_of_a_chat_is_told_to_its_own_account_alone(cx: &mut TestAppContext) {
    fn no<T>() -> Result<T, conduit_daemon::RpcError> {
        Err(refusal("net.serverError", &[]))
    }
    let compacted = || conduit_protocol::ChatCompacted {
        compacted: true,
        skipped: None,
        chat: None,
    };
    let mut wrong = vec![];
    for asked in ["clone", "branch", "compact", "compact, done"] {
        for switched in [false, true] {
            let (daemon, stores, pane, vcx) = bench(cx);
            daemon.on::<methods::ChatsGet>(|_| {
                Ok(serde_json::json!({"chat": {
                    "summary": {"id": "c1", "title": "Pond liner sizes", "updatedAtMs": 1},
                    "abilities": {"compact": true}
                }}))
            });
            stores.navigation.update(vcx, |n, cx| n.open("c1", cx));
            vcx.run_until_parked();
            let answer = match asked {
                "clone" => {
                    daemon.once::<methods::ChatsCloneShared>(no());
                    let answer = daemon.hold::<methods::ChatsCloneShared>();
                    pane.update(vcx, |p, cx| p.clone_shared(cx));
                    answer
                }
                "branch" => {
                    daemon.once::<methods::ChatsFork>(no());
                    let answer = daemon.hold::<methods::ChatsFork>();
                    pane.update(vcx, |p, cx| {
                        let store = p.chat.as_ref().unwrap().store.clone();
                        store.update(cx, |s, cx| s.fork("a1", cx)).detach();
                    });
                    answer
                }
                _ => {
                    daemon.once::<methods::ChatsCompact>(if asked == "compact" {
                        no()
                    } else {
                        Ok(compacted())
                    });
                    let answer = daemon.hold::<methods::ChatsCompact>();
                    pane.update_in(vcx, |p, window, cx| p.compact_chat(window, cx));
                    answer
                }
            };
            vcx.run_until_parked();
            let calls = daemon.calls::<methods::ChatsCloneShared>().len()
                + daemon.calls::<methods::ChatsFork>().len()
                + daemon.calls::<methods::ChatsCompact>().len();
            assert_eq!(calls, 1, "{asked}: not asked");
            if switched {
                super::first_message::switch_account(&stores, vcx);
                stores.navigation.update(vcx, |n, cx| n.reset(cx));
                vcx.run_until_parked();
            }
            stores.toasts.update(vcx, |t, _| t.toasts.clear());
            answer.release();
            vcx.run_until_parked();
            let told = stores.toasts.read_with(vcx, |t, _| t.toasts.len());
            if told != usize::from(!switched) {
                wrong.push(format!("{asked}, switched {switched}: {told} told"));
            }
        }
    }
    assert!(wrong.is_empty(), "{wrong:#?}");
}

/// That the chat is being compacted is said until the answer, whatever that is:
/// one notice then, of what came of it.
#[gpui_kit::test]
fn compacting_is_said_until_its_answer(cx: &mut TestAppContext) {
    let l10n = crate::l10n::L10n::new("en");
    let (daemon, stores, pane, vcx) = bench(cx);
    daemon.on::<methods::ChatsGet>(|_| {
        Ok(serde_json::json!({"chat": {
            "summary": {"id": "c1", "title": "Pond liner sizes", "updatedAtMs": 1},
            "abilities": {"compact": true}
        }}))
    });
    stores.navigation.update(vcx, |n, cx| n.open("c1", cx));
    vcx.run_until_parked();
    let done = conduit_protocol::ChatCompacted {
        compacted: true,
        skipped: None,
        chat: None,
    };
    for (answer, want) in [
        (Ok(done), l10n.hermes_context_compacted()),
        (
            Err(refusal("net.serverError", &[])),
            l10n.hermes_context_compact_failed(),
        ),
    ] {
        stores.toasts.update(vcx, |t, _| t.toasts.clear());
        daemon.once::<methods::ChatsCompact>(answer);
        let held = daemon.hold::<methods::ChatsCompact>();
        pane.update_in(vcx, |p, window, cx| p.compact_chat(window, cx));
        let said = |ms: u64, vcx: &mut gpui_kit::VisualTestContext| -> Vec<String> {
            vcx.executor()
                .advance_clock(std::time::Duration::from_millis(ms));
            vcx.run_until_parked();
            let toasts = stores.toasts.read_with(vcx, |t, _| t.toasts.clone());
            toasts.into_iter().map(|t| t.message).collect()
        };
        // Longer than a notice's own time: the server takes as long as it does.
        said(1000, vcx);
        assert_eq!(said(20_000, vcx), [l10n.desktop_compact_running()]);
        held.release();
        assert_eq!(said(0, vcx), [want]);
    }
}

/// The chat's model is gone: a send and a regenerate say so in the phone's
/// words, and the draft stays.
#[gpui_kit::test]
fn a_turn_refused_for_a_gone_model_says_so(cx: &mut TestAppContext) {
    let l10n = crate::l10n::L10n::new("en");
    let gone = || refusal("resource.notFound", &[("model", "retired")]);
    let (daemon, stores, pane, vcx) = bench(cx);
    stores.navigation.update(vcx, |n, cx| n.open("c1", cx));
    vcx.run_until_parked();
    daemon.on::<methods::TurnsSend>(move |_| Err(gone()));
    stores.toasts.update(vcx, |t, _| t.toasts.clear());
    pane.update_in(vcx, |p, window, cx| {
        p.send_text("Compare the routes".into(), vec![], window, cx)
    });
    vcx.run_until_parked();
    let said = |vcx: &mut gpui_kit::VisualTestContext| {
        stores.toasts.update(vcx, |t, _| {
            t.toasts.drain(..).map(|t| t.message).collect::<Vec<_>>()
        })
    };
    assert_eq!(said(vcx), vec![l10n.chat_backend_model_unavailable()]);
    pane.read_with(vcx, |p, cx| {
        assert_eq!(p.composer.read(cx).text(cx), "Compare the routes")
    });
    let chat = pane.read_with(vcx, |p, _| p.chat.as_ref().unwrap().store.clone());
    chat.update(vcx, |s, cx| {
        s.failed(
            crate::stores::chat::ChatAction::Regenerate,
            &refusal("resource.notFound", &[("model", "retired")]),
            cx,
        )
    });
    vcx.run_until_parked();
    assert_eq!(said(vcx), vec![l10n.chat_backend_model_unavailable()]);
}

/// A temporary message that did not go out for the server's `http` address: Use
/// https moves that, and sends nothing.
#[gpui_kit::test]
fn a_turn_refused_for_http_offers_https(cx: &mut TestAppContext) {
    use crate::stores::accounts::tests::{account, list};
    let l10n = crate::l10n::L10n::new("en");
    let (daemon, stores, pane, vcx) = bench(cx);
    vcx.update(|_, cx| crate::install_state_for_test(stores.clone(), cx));
    let args = [("reason", "httpsOnly")];
    daemon.on::<methods::TurnsSend>(move |_| Err(refusal("connection.offline", &args)));
    for (url, offered) in [
        ("http://chat.example", true),
        ("https://chat.example", false),
    ] {
        let mut on = account("a", "Avery", true, true);
        on.connection.url = url.into();
        stores
            .accounts
            .update(vcx, |a, cx| a.adopt(list(vec![on]), cx));
        vcx.run_until_parked();
        stores.navigation.update(vcx, |n, cx| n.new_chat(true, cx));
        vcx.run_until_parked();
        stores.toasts.update(vcx, |t, _| t.toasts.clear());
        pane.update_in(vcx, |p, window, cx| {
            p.send_text("Compare the routes".into(), vec![], window, cx)
        });
        vcx.run_until_parked();
        let toast = stores
            .toasts
            .read_with(vcx, |t, _| t.toasts.last().cloned().expect("said"));
        assert_eq!(toast.retry.is_some(), offered, "{url}");
        // Settings are named only where there is no button.
        let said = match offered {
            true => l10n.queued_needs_https(),
            false => l10n.server_takes_https_only(),
        };
        assert_eq!(toast.message, said);
        let Some(run) = toast.retry else { continue };
        assert_eq!(toast.action_label, Some(l10n.server_https_offer_accept()));
        let sent = daemon.calls::<methods::TurnsSend>().len();
        assert!(daemon.calls::<methods::ServersUseHttps>().is_empty());
        daemon.returns::<methods::ServersUseHttps>(
            serde_json::from_value(serde_json::json!({"outcome": "done"})).unwrap(),
        );
        vcx.update(|window, _| window.activate_window());
        // With another account in use, whose address is an `http` one as well, the
        // notice of the last one moves nothing.
        for (id, moved) in [("b", 0), ("a", 1)] {
            let mut on = account(id, "Avery", true, true);
            on.connection.url = url.into();
            let mut accounts = list(vec![on]);
            accounts.active_account_id = Some(id.into());
            stores.accounts.update(vcx, |a, cx| a.adopt(accounts, cx));
            vcx.run_until_parked();
            vcx.update(|_, cx| (run.0)(cx));
            vcx.run_until_parked();
            assert_eq!(daemon.calls::<methods::ServersUseHttps>().len(), moved);
        }
        assert_eq!(daemon.calls::<methods::TurnsSend>().len(), sent);
    }
}

/// A backend that cannot take the turn is named with what to do, for a send
/// and for a Regenerate.
#[gpui_kit::test]
fn a_turn_refused_for_its_backend_says_what_to_do(cx: &mut TestAppContext) {
    let l10n = crate::l10n::L10n::new("en");
    let (daemon, stores, pane, vcx) = bench(cx);
    stores.navigation.update(vcx, |n, cx| n.open("c1", cx));
    vcx.run_until_parked();
    let said = |vcx: &mut gpui_kit::VisualTestContext| {
        stores.toasts.update(vcx, |t, _| {
            t.toasts.drain(..).map(|t| t.message).collect::<Vec<_>>()
        })
    };
    for (reason, words) in [
        (
            "openWebUiSignedOut",
            l10n.chat_backend_sign_in_required("Open WebUI"),
        ),
        (
            "libreChatSignedOut",
            l10n.chat_backend_sign_in_required("LibreChat"),
        ),
        (
            "hermesAwaitsSignIn",
            l10n.chat_backend_sign_in_required("Hermes"),
        ),
        ("hermesNotConfigured", l10n.chat_backend_hermes_not_set_up()),
        ("hermesTurnedOff", l10n.chat_backend_hermes_turned_off()),
    ] {
        let refused = move || refusal("auth.unauthenticated", &[("reason", reason)]);
        daemon.on::<methods::TurnsSend>(move |_| Err(refused()));
        said(vcx);
        pane.update_in(vcx, |p, window, cx| {
            p.send_text("Compare the routes".into(), vec![], window, cx)
        });
        vcx.run_until_parked();
        assert_eq!(said(vcx), vec![words.clone()], "{reason}");
        let chat = pane.read_with(vcx, |p, _| p.chat.as_ref().unwrap().store.clone());
        chat.update(vcx, |s, cx| {
            s.failed(crate::stores::chat::ChatAction::Regenerate, &refused(), cx)
        });
        vcx.run_until_parked();
        assert_eq!(said(vcx), vec![words], "{reason}");
    }
}

/// With no model left at all, a chat still sends naming none, and the refusal
/// is said: the composer never stays silent.
#[gpui_kit::test]
fn a_chat_with_no_models_left_says_that_its_model_is_gone(cx: &mut TestAppContext) {
    let l10n = crate::l10n::L10n::new("en");
    let (daemon, stores, pane, vcx) = bench(cx);
    daemon.returns::<methods::ModelsList>(conduit_protocol::ModelList::default());
    daemon.on::<methods::TurnsSend>(|_| Err(refusal("resource.notFound", &[("model", "retired")])));
    stores.navigation.update(vcx, |n, cx| n.open("c1", cx));
    vcx.run_until_parked();
    stores.toasts.update(vcx, |t, _| t.toasts.clear());
    pane.update_in(vcx, |p, window, cx| {
        p.send_text("Compare the routes".into(), vec![], window, cx)
    });
    vcx.run_until_parked();
    let said = stores.toasts.update(vcx, |t, _| {
        t.toasts.drain(..).map(|t| t.message).collect::<Vec<_>>()
    });
    assert_eq!(said, vec![l10n.chat_backend_model_unavailable()]);
}

/// A branch made of a chat, or a note made of an answer or of the words typed, is its own
/// account's: once another one is in charge it opens nothing there, and says nothing.
#[gpui_kit::test]
fn what_was_made_of_a_chat_is_told_to_its_own_account_alone(cx: &mut TestAppContext) {
    use crate::views::chat::actions::{RowCommand, RowContext, run};
    let mut wrong = vec![];
    for (made, refused) in [
        ("branch", false),
        ("answer", false),
        ("answer", true),
        ("words", false),
    ] {
        for switched in [false, true] {
            let (daemon, stores, pane, vcx) = bench(cx);
            daemon.on::<methods::ChatsFork>(|_| Ok(serde_json::json!({"chatId": "branched"})));
            daemon.on::<methods::NotesSave>(move |_| {
                if refused {
                    return Err(refusal("net.serverError", &[]));
                }
                Ok(serde_json::json!({"summary": {"id": "n1", "title": "", "updatedAtMs": 1}}))
            });
            stores.navigation.update(vcx, |n, cx| n.open("c1", cx));
            vcx.run_until_parked();
            let (branch, note) = (
                daemon.hold::<methods::ChatsFork>(),
                daemon.hold::<methods::NotesSave>(),
            );
            match made {
                "branch" => {
                    let store = pane.read_with(vcx, |p, _| p.chat.as_ref().unwrap().store.clone());
                    let ctx = RowContext {
                        store: store.downgrade(),
                        pane: Some(pane.downgrade()),
                        quick_ask: None,
                        key: "a1".into(),
                        target: "a1".into(),
                        parts: vec![],
                        mergeable: vec![],
                        position: gpui_kit::Point::default(),
                    };
                    vcx.update(|window, cx| run(ctx, RowCommand::Fork, window, cx));
                }
                "answer" => {
                    pane.update(vcx, |p, cx| p.save_answer_as_note("Sow thinly.".into(), cx));
                }
                _ => pane.update_in(vcx, |p, window, cx| {
                    p.save_as_note("Glaze ratios".into(), window, cx)
                }),
            }
            vcx.run_until_parked();
            let calls = daemon.calls::<methods::ChatsFork>().len()
                + daemon.calls::<methods::NotesSave>().len();
            assert_eq!(calls, 1, "{made}: not asked");
            if switched {
                super::first_message::switch_account(&stores, vcx);
                stores.navigation.update(vcx, |n, cx| n.reset(cx));
                vcx.run_until_parked();
            }
            stores.toasts.update(vcx, |t, _| t.toasts.clear());
            branch.release();
            note.release();
            vcx.run_until_parked();
            let told = stores.toasts.read_with(vcx, |t, _| t.toasts.len());
            let opened =
                (stores.navigation).read_with(vcx, |n, _| n.selected_chat() == Some("branched"));
            let here = !switched;
            if told != usize::from(here) || opened != (here && made == "branch") {
                wrong.push(format!(
                    "{made}, refused {refused}, switched {switched}: {told} told, opened {opened}"
                ));
            }
        }
    }
    assert!(wrong.is_empty(), "{wrong:#?}");
}

/// The question before a message is deleted closes as another account takes charge.
#[gpui_kit::test]
fn a_messages_delete_is_asked_of_one_account(cx: &mut TestAppContext) {
    use crate::stores::accounts::tests::{other, two};
    use crate::views::chat::actions::{RowCommand, RowContext, run};
    use crate::views::sheet::bench::{libre_chat, wrongly_asked};
    let mut wrong = vec![];
    for (first, next) in [
        (two(), None),
        (two(), Some(other())),
        (two(), Some(libre_chat("l"))),
    ] {
        let (daemon, stores, pane, vcx) = bench(cx);
        stores.accounts.update(vcx, |a, cx| a.adopt(first, cx));
        let mut chat = chat_a(serde_json::json!([
            {"id": "u1", "role": "user", "content": "Any herons?", "timestampMs": 1},
        ]));
        if let Some(d) = chat.chat.as_mut() {
            d.abilities.delete_messages = true;
        }
        daemon.returns::<methods::ChatsGet>(chat);
        daemon.on::<methods::MessagesDelete>(|_| Ok(serde_json::json!({"count": 1})));
        stores.navigation.update(vcx, |n, cx| n.open("chat-a", cx));
        vcx.run_until_parked();
        let store = pane.read_with(vcx, |p, _| p.chat.as_ref().unwrap().store.clone());
        let ctx = RowContext {
            store: store.downgrade(),
            pane: Some(pane.downgrade()),
            quick_ask: None,
            key: "u1".into(),
            target: "u1".into(),
            parts: vec![],
            mergeable: vec![],
            position: gpui_kit::Point::default(),
        };
        let sent = || {
            let calls = daemon.calls::<methods::MessagesDelete>();
            calls.iter().filter(|c| c["dryRun"] == false).count()
        };
        wrong.extend(wrongly_asked(&stores, next, sent, vcx, |vcx| {
            vcx.update(|window, cx| run(ctx, RowCommand::Delete, window, cx))
        }));
    }
    assert!(wrong.is_empty(), "{wrong:#?}");
}
